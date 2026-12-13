#!/usr/bin/env node
// lane-host.mjs — runs one pi lane HEADLESS (pi --mode rpc) as a plain process under systemd
// (fleet-lane@<lane>.service). No tmux, no TUI: measured 2026-10-05, the TUI used 3-4x the CPU of
// RPC mode for identical model output (10.2 s vs 2.6-3.1 s).
//
//   node lane-host.mjs <lane> -- <pi args...>        (started by run-lane.sh; initial prompt in $LANE_MSG)
//
// What it does:
//   - spawns pi in RPC mode, sends the boot prompt, and exits when pi exits (systemd restarts it)
//   - control socket ~/.fleet/lanes/<lane>.sock: JSON lines {type:"prompt"|"steer"|"abort", message}
//     — the inbox delivers here; prompts while busy are queued as follow-ups
//   - answers extension dialogs automatically (cancel), so a lane can never sit on a prompt
//   - writes a readable event log ~/.fleet/lanes/<lane>.events.log (tail -f it to watch a lane)
//     and a state file ~/.fleet/lanes/<lane>.state.json {pid, busy, since, last_event_at, ...}
import { spawn, execFileSync } from "node:child_process";
import net from "node:net";
import { appendFileSync, writeFileSync, readFileSync, statSync, renameSync, unlinkSync, existsSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";

const lane = process.argv[2];
const sep = process.argv.indexOf("--");
if (!lane || sep < 0) { console.error("usage: lane-host.mjs <lane> -- <pi args...>"); process.exit(2); }
const piArgs = process.argv.slice(sep + 1);
const LD = join(homedir(), ".fleet", "lanes");
const LOG = join(LD, `${lane}.events.log`), STATE = join(LD, `${lane}.state.json`), SOCK = join(LD, `${lane}.sock`);

const ts = () => new Date().toISOString().slice(11, 19);
let lastLogErr = null, logErrCount = 0;
function log(line) {
  try { if (statSync(LOG).size > 5e6) renameSync(LOG, LOG + ".1"); } catch {}
  try {
    appendFileSync(LOG, `${ts()} ${line}\n`);
    if (logErrCount > 0) {
      try { process.stderr.write(`${ts()} \u2714 recovered appending to ${LOG} after ${logErrCount} failure(s)\n`); } catch {}
      lastLogErr = null;
      logErrCount = 0;
    }
  } catch (e) {
    // The event log sits in the SAME directory as the authoritative files, so the failure that triggered a report
    // can be the failure that prevents writing the report - a full or read-only filesystem fails both (review P1).
    // Reporting it to a file that cannot be written is reporting it to nobody, so fall back to stderr, which the
    // systemd unit captures, and say which file could not be written.
    try { process.stderr.write(`${ts()} ${line}\n`); } catch {}
    const errStr = String((e && e.message) || e);
    // Coalesce repeated storage failure warnings so repeated RPC records do not flood stderr (fleet-60t4)
    if (lastLogErr !== errStr) {
      lastLogErr = errStr;
      logErrCount = 1;
      try { process.stderr.write(`${ts()} \u2716 could not append to ${LOG} (${errStr})\n`); } catch {}
    } else {
      logErrCount++;
    }
  }
}
const state = { lane, pid: null, host_pid: process.pid, busy: false, since: new Date().toISOString(), last_event_at: null, turn_start_at: null, last_turn_at: null, turns: 0, dialogs_cancelled: 0, model: (() => { const i = piArgs.indexOf("--model"); return i >= 0 ? piArgs[i + 1] : null; })() };
const saveState = () => writeStateAtomic(STATE, state, log);   // atomic, and LOUD if it fails (fleet-htlr)

const pi = spawn("pi", ["--mode", "rpc", ...piArgs], { stdio: ["pipe", "pipe", "pipe"], env: process.env });
state.pid = pi.pid; saveState();
log(`--- lane ${lane} started: pi pid ${pi.pid}`);
let seq = 0;
const send = (cmd) => { if (pi.stdin.writable) pi.stdin.write(JSON.stringify({ id: `h${++seq}`, ...cmd }) + "\n"); };
const queue = (message, how = "followUp") => send(state.busy ? { type: "prompt", message, streamingBehavior: how } : { type: "prompt", message });

const short = (s, n = 300) => { s = String(s ?? "").replace(/\s+/g, " ").trim(); return s.length > n ? s.slice(0, n - 1) + "…" : s; };
let textBuf = "";
// per-run accounting: pi's own CPU (not its tool children), LLM calls, tool calls, context size.
// One JSON line per run in <lane>.turns.jsonl, so CPU per turn can be tied to context size and tool use.
const TURNS = join(LD, `${lane}.turns.jsonl`);
const piCpu = () => { try { const f = readFileSync(`/proc/${pi.pid}/stat`, "utf8").split(") ")[1].split(" "); return (+f[11] + +f[12]) / 100; } catch { return null; } };
let run = null;

// ---- provider failover: a lane must not stall because one subscription ran out --------------------
// Quota/rate/auth errors that survive pi's own retries put the provider in cooldown for the whole VM
// (~/.fleet/model-cooldown.json, read by pick-model.sh) and move this lane to the next model in its
// role's rotation, then tell it to continue. Each switch is logged and recorded in <lane>.model.
// The pointer and the state file are AUTHORITATIVE for the lane's model (see the note in failover()), so a
// failed write must be reported rather than swallowed: fleet-htlr. The writers live in lane-record.mjs so they
// can be tested without launching a lane.
import { writePointer, writeStateAtomic } from './lane-record.mjs';
import { cooldownUntil } from './quota-horizon.mjs';

const QUOTA_RE = /quota|rate.?limit|usage limit|exceeded|insufficient|balance|credit|payment|\b402\b|\b429\b|overloaded|too many requests|resource.?exhausted/i;
const AUTH_RE = /unauthori[sz]ed|\b401\b|\b403\b|invalid api key|expired|not logged in|login/i;
// fleet-2y1x review P1: an UNREGISTERED model error ("pi-claude-code-provider/sonnet not registered",
// "Model not found") matched neither QUOTA_RE nor AUTH_RE, so failover() never ran for it - the lane just
// died looking idle (web-uplift's reviewer), and quota-horizon's 24 h unregistered cooldown was dead code.
const UNREG_RE = /not registered|model not found|no such model/i;
const CD = join(homedir(), ".fleet", "model-cooldown.json");
let curModel = (() => { const i = piArgs.indexOf("--model"); return i >= 0 ? piArgs[i + 1] : null; })();
let lastSwitch = 0, errStreak = 0;
function failover(errMsg) {
  if (!curModel || Date.now() - lastSwitch < 120000) return;
  // HOW LONG to cool down, decided from the error itself (fleet-2y1x): a 429 that carries a reset date
  // is a HORIZON, not a rate limit - the old flat 90/20 minutes turned a weekly/monthly exhaustion into a
  // re-selection loop every 90 minutes (live tonight: kimi weekly-exhausted, 90-minute cooldown).
  const hz = cooldownUntil(errMsg);
  // WHO to cool (rebase-review P2): an unregistered-model error usually NAMES the model it is about
  // ("model pi-claude-code-provider/sonnet not registered") - which can differ from curModel when a
  // failover target is rejected at first use. Cool the NAMED provider when one is present; only fall
  // back to curModel's provider when the error does not name one.
  let prov = curModel.split("/")[0];
  if (hz.reason === "unregistered") {
    const named = String(errMsg).match(/([a-z0-9][a-z0-9-]{2,})\/([a-z0-9][a-z0-9._*-]*)/i);
    if (named) prov = named[1].toLowerCase();
  }
  let cd = {}; try { cd = JSON.parse(readFileSync(CD, "utf8")); } catch {}
  cd[prov] = new Date(hz.untilMs).toISOString();
  try { writeFileSync(CD, JSON.stringify(cd)); } catch {}
  try { execFileSync("bash", [join(homedir(), "fleet/remote/pi-config.sh"), "--subagents-only"], { encoding: "utf8", timeout: 10000 }); } catch {}
  let next = null;
  // fleet-ccfq: a reviewer must never fail over INTO the implementer's model family. The conf records the
  // implementer's model (IMPL_MODEL, written at spawn); pass it to pick-model so every pick the failover
  // makes - each candidate step of the g505 walk below - applies the same exclusion the spawn-time pick did.
  let failoverEnv = process.env;
  try {
  const im = (readFileSync(join(LD, `${lane}.conf`), "utf8").match(/^IMPL_MODEL=(.*)$/m) || [])[1] || "";
  const impl = im.replace(/^'(.*)'$/, "$1").trim();
  if ((process.env.FLEET_ROLE || "implementer") === "reviewer" && impl) failoverEnv = { ...process.env, FLEET_IMPL_MODEL: impl };
  } catch {}
  // g505 (landed): preflight candidates against registered models (model-windows.json) and fail loudly when
  // no registered candidate exists - task/review halted, coord notified, lane marked stuck.
  let candidate = curModel;
  const tried = new Set([curModel]);
  for (let attempt = 0; attempt < 10; attempt++) {
  let candidateNext = null;
  try {
    candidateNext = execFileSync("bash", [
      join(homedir(), "fleet/remote/pick-model.sh"),
      process.env.FLEET_ROLE || "implementer",
      lane,
      "--next",
      candidate
    ], { encoding: "utf8", timeout: 20000, env: failoverEnv }).trim();
  } catch {}
  if (!candidateNext || tried.has(candidateNext)) break;
  tried.add(candidateNext);
  candidate = candidateNext;
  let mw = null;
  try {
    const content = readFileSync(join(homedir(), ".fleet", "model-windows.json"), "utf8");
    mw = JSON.parse(content);
  } catch {}
  if (mw && typeof mw === "object" && Boolean(mw[candidateNext])) {
    next = candidateNext;
    break;
  }
  log(`ℹ failover candidate ${candidateNext} not in model-windows.json; checking next`);
  }
  if (!next) {
  const failMsg = `[failover] Lane ${lane} (${curModel}) failed over on ${prov} (${short(errMsg, 120)}) but no registered candidate is available in rotation. Task/review halted with no verdict.`;
  log(`✖ ${failMsg}`);
  state.stuck = `failover failed: no registered model available (${short(errMsg, 100)})`;
  saveState();
  try {
    const port = process.env.FLEET_INBOX_PORT || "7777";
    const payload = JSON.stringify({ to: "coord", from_lane: lane, text: failMsg });
    execFileSync("curl", ["-s", "-m", "10", "-X", "POST", "-H", "content-type: application/json", "--data-binary", payload, `http://localhost:${port}/msg`], { timeout: 15000 });
  } catch {}
  send({ type: "abort" });
  return;
  }
  const [provider, ...rest] = next.split("/");
  lastSwitch = Date.now();
  send({ type: "set_model", provider, modelId: rest.join("/") });
  log(`⇄ ${curModel} failed (${short(errMsg, 140)}); cooling ${hz.desc}; switched to ${next}`);
  writePointer(LD, lane, next, log);
  const from = curModel; curModel = next; state.model = next;
  // Note: <lane>.model on disk and state.json are authoritative; child pi's process env is snapshotted at spawn
  process.env.FLEET_MODEL = next;
  saveState();
  setTimeout(() => queue(`[fleet] Your model ${from} stopped answering (${short(errMsg, 160)}). You are now on ${next}. Continue exactly where you left off.`), 3000);
}
function onRecord(r) {
  state.last_event_at = new Date().toISOString();
  switch (r.type) {
    case "agent_start": state.busy = true; state.turn_start_at = new Date().toISOString(); state.turns++; if (!run) run = { t0: Date.now(), cpu0: piCpu(), llm: 0, tools: 0, ctx: 0, out: 0 }; break;
    case "agent_settled": {
      state.busy = false;
      state.turn_start_at = null;
      state.last_turn_at = new Date().toISOString();
      if (run) {
        const cpu = run.cpu0 === null ? null : +(piCpu() - run.cpu0).toFixed(2);
        state.cpu_s_total = +((state.cpu_s_total || 0) + (cpu || 0)).toFixed(1);
        try {
  appendFileSync(TURNS, JSON.stringify({ at: new Date().toISOString(), wall_s: Math.round((Date.now() - run.t0) / 1000), pi_cpu_s: cpu, llm_calls: run.llm, tool_calls: run.tools, ctx_tokens: run.ctx, out_tokens: run.out, model: state.model }) + "\n");
} catch (e) {
  // fleet-bbj2: this catch used to be EMPTY, and this is the ONLY place that records which model a turn
  // actually ran. The ask is recorded append-only (fleet-kf7u) and the audit compares it against these
  // per-turn models to detect a lane that ran a model nobody asked for. A swallowed write error therefore
  // makes the substituted turn MISSING from the evidence, the comparison finds a match, and the
  // substitution is CLEARED - a false clear produced by a silent failure. An instrument that cannot see
  // its own failure reports success. So: count it, keep the reason, save it where the audit and the
  // operator can both see it, and say it out loud on the lane's event log.
  state.turns_append_failed = (state.turns_append_failed || 0) + 1;
  state.last_turns_append_error = short(String(e && e.message || e), 200);
  state.last_turns_append_at = new Date().toISOString();
  log(`✖ lane ${lane}: the per-turn record could NOT be appended to ${TURNS} (${state.last_turns_append_error}) - the model for this turn is UNRECORDED, so an audit comparing it will see a match it cannot justify (fleet-bbj2)`);
  try { saveState(); } catch (e2) { log(`✖ lane ${lane}: could not persist the turns-append failure either: ${short(String(e2 && e2.message || e2), 120)}`); }
}
        log(`· idle (run: ${run.llm} llm calls, ${run.tools} tools, pi cpu ${cpu}s, ctx ${Math.round(run.ctx / 1000)}k)`);
        run = null;
      } else log("· idle");
      break;
    }
    case "message_update": { const e = r.assistantMessageEvent; if (e?.type === "text_delta") textBuf += e.delta; break; }
    case "message_end": {
      const m = r.message || {};
      if (m.role === "assistant") {
        if (run) { run.llm++; const u = m.usage || {}; run.ctx = (u.input || 0) + (u.cacheRead || 0) + (u.cacheWrite || 0); run.out += u.output || 0; }
        const actualModel = m.provider ? `${m.provider}/${m.model}` : (m.model || state.model);
        if (actualModel) {
          state.model = actualModel;
          if (actualModel !== curModel) {
            log(`ℹ runtime model updated: ${curModel || "?"} -> ${actualModel}`);
            curModel = actualModel;
            writePointer(LD, lane, actualModel, log);
            // Note: <lane>.model on disk and state.json are authoritative; child pi's process env is snapshotted at spawn
            process.env.FLEET_MODEL = actualModel;
          }
        }
        if (textBuf.trim()) log(`✎ ${short(textBuf, 600)}`);
        if (m.stopReason === "error") {
          log(`✖ model error: ${short(m.errorMessage, 400)}`);
          const em = String(m.errorMessage || "");
          if (QUOTA_RE.test(em) || AUTH_RE.test(em) || UNREG_RE.test(em)) { if (++errStreak >= 2) { errStreak = 0; failover(em); } }
        } else errStreak = 0;
      } else if (m.role === "user") {
        const c = typeof m.content === "string" ? m.content : (m.content || []).map((x) => x.text || "").join(" ");
        log(`▶ ${short(c, 300)}`);
      }
      textBuf = ""; break;
    }
    case "tool_execution_start": { if (run) run.tools++; const a = r.args || {}; log(`⚙ ${r.toolName}: ${short(a.command ?? a.path ?? a.action ?? a.task ?? JSON.stringify(a), 240)}`); break; }
    case "tool_execution_end": if (r.isError) log(`  ✖ ${r.toolName} failed`); break;
    case "compaction_start": log("… compacting"); break;
    case "auto_retry_end": if (r.success === false && (QUOTA_RE.test(r.finalError || "") || AUTH_RE.test(r.finalError || "") || UNREG_RE.test(r.finalError || ""))) failover(String(r.finalError)); break;
    case "auto_retry_start": log(`↻ retry: ${short(r.errorMessage, 200)}`); break;
    case "extension_ui_request":
      if (["select", "confirm", "input", "editor"].includes(r.method)) {
        // Headless lane: nobody can answer. Cancel immediately so the extension proceeds.
        send({ type: "extension_ui_response", id: r.id, cancelled: true });
        state.dialogs_cancelled++; log(`☐ dialog cancelled: ${short(r.title || r.message, 160)}`);
      } else if (r.method === "notify") log(`ℹ ${short(r.message, 240)}`);
      break;
    case "response": if (r.success === false) log(`✖ ${r.command}: ${short(r.error, 240)}`); break;
  }
  saveState();
}

// strict LF framing (not readline: U+2028/2029 are valid inside JSON strings)
let buf = Buffer.alloc(0);
pi.stdout.on("data", (chunk) => {
  buf = Buffer.concat([buf, chunk]);
  let i;
  while ((i = buf.indexOf(10)) >= 0) {
    const line = buf.subarray(0, i).toString("utf8").replace(/\r$/, ""); buf = buf.subarray(i + 1);
    if (!line) continue;
    try { onRecord(JSON.parse(line)); } catch {}
  }
});
pi.stderr.on("data", (d) => { const s = String(d).trim(); if (s && !/missing pricing/.test(s)) log(`stderr: ${short(s, 300)}`); });

// control socket
// CONNECT-BEFORE-UNLINK (fleet-aese, the P1 half). This used to unlinkSync(SOCK) unconditionally:
// a second instance starting while the first still lived STOLE the socket, and every message already
// queued inside the first instance's pi was orphaned - measured 2026-10-11 on imp-ejdw, where a ~5h
// duplicate drained non-FIFO and 13 delivered messages were NEVER read (a message that is never read
// is worse than one that is late, because nobody knows it existed). The mechanism is armed on every
// restart, not a historical incident. Now: if anything ANSWERS on the socket, a live instance owns
// this lane and this process REFUSES to take over, loudly - the operator can stop the old lane or
// set FLEET_LANE_TAKEOVER=1 to force it, knowing the old queue dies with the old instance.
function liveInstance(sock, timeoutMs = 1500) {
  return new Promise((resolve) => {
    let settled = false;
    const done = (alive) => { if (!settled) { settled = true; resolve(alive); } };
    let c;
    try { c = net.connect(sock); } catch { return done(false); }
    c.setTimeout(timeoutMs);
    c.on("connect", () => { try { c.end(); } catch {} done(true); });
    c.on("error", () => done(false));      // ECONNREFUSED/ENOENT: stale or dead - safe to unlink
    c.on("timeout", () => { try { c.destroy(); } catch {} done(false); });
  });
}
const pre = await liveInstance(SOCK);
if (pre && !process.env.FLEET_LANE_TAKEOVER) {
  log(`\u2716 REFUSING TO START (fleet-aese): ${SOCK} is answered by a LIVE instance of lane ${lane} - taking it over would silently orphan every message already queued in that instance's pi. Stop the old lane first (fleet park ${lane}, or kill its lane-host), or set FLEET_LANE_TAKEOVER=1 to force the takeover and lose its queued messages.`);
  try { pi.kill("SIGTERM"); } catch {}
  process.exit(3);
}
try { unlinkSync(SOCK); } catch {}
const server = net.createServer((c) => {
  let b = "";
  c.on("data", (d) => {
    b += d; let i;
    while ((i = b.indexOf("\n")) >= 0) {
      const line = b.slice(0, i); b = b.slice(i + 1);
      let cmd; try { cmd = JSON.parse(line); } catch { c.write(JSON.stringify({ ok: false, error: "bad json" }) + "\n"); continue; }
      if (cmd.type === "abort") send({ type: "abort" });
      else if (cmd.type === "steer") queue(String(cmd.message), "steer");
      else if (cmd.type === "prompt") queue(String(cmd.message), "followUp");
      else if (cmd.type === "state") { c.write(JSON.stringify(state) + "\n"); continue; }
      else { c.write(JSON.stringify({ ok: false, error: "type: prompt|steer|abort|state" }) + "\n"); continue; }
      c.write(JSON.stringify({ ok: true, busy: state.busy }) + "\n");
    }
  });
  c.on("error", () => {});
});
server.listen(SOCK);

if (process.env.LANE_MSG) queue(process.env.LANE_MSG);

let stopping = false;
function shutdown(sig) {
  if (stopping) return; stopping = true; log(`--- ${sig}: stopping pi`);
  try { pi.stdin.end(); } catch {}
  setTimeout(() => { try { pi.kill("SIGKILL"); } catch {} }, 15000).unref();
}
process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("SIGINT", () => shutdown("SIGINT"));
function cleanupAndExit(code = 1) {
  state.busy = false; state.pid = null; state.turn_start_at = null; saveState();
  try { server.close(); unlinkSync(SOCK); } catch {}
  process.exit(code);
}

pi.on("error", (err) => {
  log(`--- pi process error: ${err}`);
  cleanupAndExit(1);
});
pi.on("exit", (code, sig) => {
  log(`--- pi exited code=${code} sig=${sig}`);
  cleanupAndExit(stopping ? 0 : (code ?? 1) || 1);
});

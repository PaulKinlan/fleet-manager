#!/usr/bin/env node
// sdk-host/host.mjs — ALL pi lanes of this VM in ONE Node process, via the pi SDK (fleet-9qb).
//
// Why: per lane, a separate `pi --mode rpc` process costs ~13 s CPU per (re)start (runtime + session +
// extension load) and 130-270 MB RAM. Here the runtime, model registry and extension modules load once;
// each lane is an AgentSession. Restart/fresh of a lane is a session swap, not a process start.
//
// Contract kept identical to lane-host.mjs, so inbox/status/watchdog/reaper/lanes.sh don't care which
// host runs a lane: per-lane control socket ~/.fleet/lanes/<lane>.sock (JSON lines prompt|steer|abort|state),
// event log <lane>.events.log, state file <lane>.state.json, run log <lane>.turns.jsonl.
// Host control: ~/.fleet/sdk-host.sock  {cmd:"start"|"stop"|"restart"|"fresh"|"list", lane, reason}
//
// Per-lane environment: one process has one process.env, but lanes need their own FLEET_LANE,
// BEADS_ACTOR, FLEET_WORKDIR... Every lane's work runs inside an AsyncLocalStorage context, and
// child_process is patched to overlay that lane's env on anything spawned from it (bash tool, sub-agents,
// extensions). So `fleet-gate`, `bd`, the reaper and sub-agents all still see the right lane.
import { AsyncLocalStorage } from "node:async_hooks";
import cp from "node:child_process";
import { syncBuiltinESMExports } from "node:module";
import net from "node:net";
import { appendFileSync, writeFileSync, readFileSync, readdirSync, statSync, renameSync, unlinkSync, existsSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";
import { workflowContextStorage, wrapSubagentTool } from "../remote/subagent-guard.mjs";

const HOME = homedir(), LD = join(HOME, ".fleet", "lanes"), HOST_SOCK = join(HOME, ".fleet", "sdk-host.sock");
const HOSTLOG = join(HOME, ".fleet", "sdk-host.log");
const ts = () => new Date().toISOString().slice(11, 19);
const hlog = (s) => { try { appendFileSync(HOSTLOG, `${new Date().toISOString()} ${s}\n`); } catch {} };

// museExtensions: the lane's extension list plus pi-muse-msp when it is installed and not already there (the
// image on disk differs between VMs: a package install is a network operation, and a VM where it failed must
// still start every lane that does not need it — see tests/muse.test.sh case 5).
const MUSE_EXT = join(HOME, ".pi/agent/npm/node_modules/pi-muse-msp");
// Only for lanes that can reach a muse model (their model or their rotation, which is also the failover walk):
// since pi 1.10 the provider starts `muse serve` when the session starts, not on the first muse turn, and on
// project-vm that start spun at 100% CPU and held coord's restart for 2-3 min (fleet-tuss0, 2026-12-12).
// coord/merger/hub rotations exclude muse on purpose, so they no longer pay for it.
const wantsMuse = (p) => /muse/i.test(`${p?.model || ""} ${p?.env?.FLEET_ROTATION || ""}`);
function museExtensions(exts, p) {
  const list = Array.isArray(exts) ? [...exts] : [];
  if (p && !wantsMuse(p)) return list.filter((e) => !String(e).includes("pi-muse-msp"));
  if (!existsSync(MUSE_EXT)) return list;
  if (list.some((e) => String(e).includes("pi-muse-msp"))) return list;
  return [...list, MUSE_EXT];
}
process.on("unhandledRejection", (e) => hlog(`unhandledRejection ${e?.stack || e}`));
process.on("uncaughtException", (e) => {
  hlog(`uncaughtException ${e?.stack || e}`);
  process.exit(1);
});

// ---- per-lane env for child processes -------------------------------------------------------------
const als = new AsyncLocalStorage();
globalThis.__fleetLaneStorage = als;
function withLaneEnv(args, optIdx) {
  const st = als.getStore(); if (!st) return args;
  let i = args.findIndex((a, k) => k >= optIdx && a && typeof a === "object" && !Array.isArray(a));
  if (i < 0) { i = Math.max(optIdx, args.length); while (args.length < i) args.push(undefined); if (typeof args[i - 1] === "function") { args.splice(i - 1, 0, {}); i = i - 1; } else args[i] = {}; }
  const o = args[i]; args[i] = { ...o, env: { ...(o.env || process.env), ...st.env } };
  return args;
}
for (const [fn, idx] of [["spawn", 1], ["spawnSync", 1], ["execFile", 1], ["execFileSync", 1], ["exec", 1], ["execSync", 1], ["fork", 1]]) {
  const orig = cp[fn];
  cp[fn] = function (...args) {
    // spawn(cmd, [args], opts) / exec(cmd, opts, cb): options are the first plain object after the command
    if (fn === "spawn" || fn === "spawnSync" || fn === "execFile" || fn === "execFileSync" || fn === "fork") {
      if (!Array.isArray(args[1])) args.splice(1, 0, []);
      return orig.apply(this, withLaneEnv(args, 2));
    }
    return orig.apply(this, withLaneEnv(args, 1));
  };
}
syncBuiltinESMExports();

// SDK is imported AFTER the patch so its modules bind to the patched child_process.
const SDK = await import("@earendil-works/pi-coding-agent");
const { createAgentSessionServices, createAgentSessionFromServices, SessionManager, ModelRuntime, SettingsManager, getAgentDir, createBashToolDefinition } = SDK;
const agentDir = getAgentDir();
const modelRuntime = await ModelRuntime.create({ agentDir });
const JOURNAL = join(HOME, "journal");

const short = (s, n = 300) => { s = String(s ?? "").replace(/\s+/g, " ").trim(); return s.length > n ? s.slice(0, n - 1) + "…" : s; };
const QUOTA_RE = /quota|rate.?limit|usage limit|exceeded|insufficient|balance|credit|payment|\b402\b|\b429\b|overloaded|too many requests|resource.?exhausted/i;
const AUTH_RE = /unauthori[sz]ed|\b401\b|\b403\b|invalid api key|expired|not logged in|login/i;

const lanes = new Map();   // lane -> Lane

async function prepare(lane) {
  // async: a lane's preparation (model preflight can wait minutes) must not freeze the other lanes
  const out = await new Promise((res, rej) => cp.execFile("bash", [join(HOME, "fleet/remote/run-lane.sh"), lane], { env: { ...process.env, FLEET_PREPARE_JSON: "1" }, encoding: "utf8", timeout: 600000, maxBuffer: 8 << 20 }, (e, o) => e ? rej(e) : res(o)));
  const p = JSON.parse(out.trim().split("\n").pop());
  const env = {}; for (const [k, v] of Object.entries(p.env || {})) if (process.env[k] !== v) env[k] = v;
  delete env.FLEET_PREPARE_JSON; delete env.LANE_MSG; delete env.FLEET_PI_EXT; delete env._;
  p.laneEnv = env; return p;
}

class Lane {
  constructor(name) {
    this.name = name; this.session = null; this.unsub = null; this.stopping = false;
    this.LOG = join(LD, `${name}.events.log`); this.STATE = join(LD, `${name}.state.json`); this.SOCK = join(LD, `${name}.sock`); this.TURNS = join(LD, `${name}.turns.jsonl`);
    this.state = { lane: name, pid: process.pid, host_pid: process.pid, host: "sdk", busy: false, since: new Date().toISOString(), last_event_at: null, turn_start_at: null, last_turn_at: null, turns: 0, model: null };
    this.textBuf = ""; this.run = null; this.errStreak = 0; this.lastSwitch = 0; this.server = null;
  }
  log(line) { try { if (statSync(this.LOG).size > 5e6) renameSync(this.LOG, this.LOG + ".1"); } catch {} try { appendFileSync(this.LOG, `${ts()} ${line}\n`); } catch {} }
  save() { try { writeFileSync(this.STATE + ".tmp", JSON.stringify(this.state)); renameSync(this.STATE + ".tmp", this.STATE); } catch {} }   // atomic: readers never see a half file

  async start() {
    const p = await prepare(this.name);
    // FLEET_MODE=lean lanes run in their worktree (run-lane.sh FLEET_LANE_CWD), so pi loads the REPO's AGENTS.md
    // as context; everything else keeps ~/journal.
    this.cwd = (p.env && p.env.FLEET_LANE_CWD && existsSync(p.env.FLEET_LANE_CWD)) ? p.env.FLEET_LANE_CWD : JOURNAL;
    this.p = p; this.ctx = { lane: this.name, env: p.laneEnv, parentProvider: p.model.split("/")[0] };
    if (p.env.CHAOS_RELAY_PROFILE && p.exts.some((e) => e.includes("chaos-relay"))) process.env.CHAOS_RELAY_PROFILE = p.env.CHAOS_RELAY_PROFILE;
    await als.run(this.ctx, async () => {
      const t0 = process.cpuUsage(), w0 = Date.now();
      const services = await createAgentSessionServices({
        cwd: this.cwd, agentDir, modelRuntime,
        // p.exts comes from run-lane.sh (the lane's role extension list, which since 2026-10-12 includes
        // pi-muse-msp). The extra below is the one extension a lane does not ask for but MUST have here:
        // pi-muse-msp registers the `muse-msp` provider, and run-lane.sh derives p.model from a rotation that
        // can name a muse model for any role. Without it the SDK path would resolve a muse model out of an
        // extension-less runtime, get a fallback, and the lane would run a DIFFERENT model than the one its
        // .model pointer, .ask-record and the bead's provenance all say — the silent substitution fleet-ry7m
        // exists to catch. Adding it only when the model is a muse one was the other option; rejected because a
        // lane's failover (below) can change the model MID-LIFE, so the extension has to be there before the
        // failure, not after it.
        resourceLoaderOptions: { noExtensions: true, additionalExtensionPaths: museExtensions(p.exts, p), appendSystemPrompt: [p.prompt] },
      });
      const found = SessionManager.findById(this.cwd, p.sid);
      const sessionManager = found ? SessionManager.open(found) : SessionManager.create(this.cwd, undefined, { id: p.sid });
      const [prov, ...rest] = p.model.split("/");
      const model = modelRuntime.getModel(prov, rest.join("/"));
      const bash = createBashToolDefinition(this.cwd, { spawnHook: (c) => ({ ...c, env: { ...c.env, ...this.ctx.env } }) });
      const { session, modelFallbackMessage } = await createAgentSessionFromServices({ services, sessionManager, model, thinkingLevel: p.thinking, customTools: [bash] });
      if (modelFallbackMessage) this.log(`ℹ ${modelFallbackMessage}`);
      await session.bindExtensions({ mode: "rpc" });
      const actualModel = session?.model?.provider ? `${session.model.provider}/${session.model.id}` : p.model;
      this.session = session; this.curModel = actualModel; this.state.model = actualModel;
      this.ctx.parentProvider = actualModel.split("/")[0];
      wrapSubagentTool(session.getToolDefinition?.("subagent"), this.ctx.parentProvider);
      for (const t of session.state?.tools || []) {
        if (t.name === "subagent") wrapSubagentTool(t, this.ctx.parentProvider);
      }
      if (actualModel !== p.model) {
        this.log(`ℹ runtime model fell back: ${p.model} -> ${actualModel}`);
        try { writeFileSync(join(LD, `${this.name}.model`), actualModel + "\n"); } catch {}
        if (p.env) p.env.FLEET_MODEL = actualModel;
        if (this.ctx?.env) this.ctx.env.FLEET_MODEL = actualModel;
        const role = p.role || p.env?.FLEET_ROLE || process.env.FLEET_ROLE || "";
        const implModel = p.env?.FLEET_IMPL_MODEL || process.env.FLEET_IMPL_MODEL || "";
        const guardBin = process.env.FLEET_FALLBACK_GUARD_BIN || join(HOME, "fleet/bin/fleet-fallback-guard");
        let refusal = null;
        try {
          const out = cp.execFileSync(guardBin, [role, implModel, p.model, actualModel], { encoding: "utf8" });
          if (out && out.includes("NOTE:")) {
            this.log(`ℹ ${out.trim()}`);
          }
        } catch (e) {
          const outText = (e.stdout || e.stderr || "").trim();
          if (e.status === 1 && outText.includes("REFUSE:")) {
            refusal = outText;
          } else {
            const why = e.code ? `cannot execute (${e.code})` : `exited ${e.status || "abnormally"}`;
            this.log(`ℹ NOTE: fallback guard ${why}; proceeding without guard`);
          }
        }
        if (refusal) {
          this.log(`✖ ${refusal}`);
          hlog(`lane ${this.name} start refused: ${refusal}`);
          try { session.dispose(); } catch {}
          throw new Error(refusal);
        }
      }
      this.unsub = session.subscribe((ev) => { try { this.onEvent(ev); } catch (e) { hlog(`${this.name} event error ${e}`); } });
      const u = process.cpuUsage(t0);
      this.log(`--- lane ${this.name} started in sdk-host pid ${process.pid} (${p.model}, thinking ${p.thinking}); setup ${((u.user + u.system) / 1e6).toFixed(2)}s cpu, ${Date.now() - w0} ms`);
    });
    this.listen(); this.state.since = new Date().toISOString(); this.save();
    if (p.msg) this.queue(p.msg);
  }

  queue(message, how = "followUp") {
    const s = this.session; if (!s) return false;
    als.run(this.ctx, () => {
      const go = s.isStreaming ? (how === "steer" ? s.steer(message) : s.followUp(message)) : s.prompt(message);
      Promise.resolve(go).catch((e) => this.log(`✖ prompt: ${short(e?.message || e, 240)}`));
    });
    return true;
  }

  onEvent(r) {
    this.state.last_event_at = new Date().toISOString();
    switch (r.type) {
      case "agent_start": this.state.busy = true; this.state.turn_start_at = new Date().toISOString(); this.state.turns++; if (!this.run) this.run = { t0: Date.now(), llm: 0, tools: 0, ctx: 0, out: 0 }; break;
      case "agent_settled": {
        this.state.busy = false;
        this.state.turn_start_at = null;
        this.state.last_turn_at = new Date().toISOString();
        if (this.run) {
          try { appendFileSync(this.TURNS, JSON.stringify({ at: new Date().toISOString(), wall_s: Math.round((Date.now() - this.run.t0) / 1000), pi_cpu_s: null, llm_calls: this.run.llm, tool_calls: this.run.tools, ctx_tokens: this.run.ctx, out_tokens: this.run.out, model: this.state.model, host: "sdk" }) + "\n"); } catch {}
          this.log(`· idle (run: ${this.run.llm} llm calls, ${this.run.tools} tools, ctx ${Math.round(this.run.ctx / 1000)}k)`); this.run = null;
        } else this.log("· idle");
        break;
      }
      case "message_update": { const e = r.assistantMessageEvent; if (e?.type === "text_delta") this.textBuf += e.delta; break; }
      case "message_end": {
        const m = r.message || {};
        if (m.role === "assistant") {
          if (this.run) { this.run.llm++; const u = m.usage || {}; this.run.ctx = (u.input || 0) + (u.cacheRead || 0) + (u.cacheWrite || 0); this.run.out += u.output || 0; }
          const actualModel = m.provider ? `${m.provider}/${m.model}` : (m.model || this.state.model);
          if (actualModel) {
            this.state.model = actualModel;
            if (actualModel !== this.curModel) {
              this.log(`ℹ runtime model updated: ${this.curModel || "?"} -> ${actualModel}`);
              this.curModel = actualModel;
              try { writeFileSync(join(LD, `${this.name}.model`), actualModel + "\n"); } catch {}
              if (this.ctx?.env) this.ctx.env.FLEET_MODEL = actualModel;
            }
          }
          if (this.textBuf.trim()) this.log(`✎ ${short(this.textBuf, 600)}`);
          if (m.stopReason === "error") {
            const em = String(m.errorMessage || ""); this.log(`✖ model error: ${short(em, 400)}`);
            if (QUOTA_RE.test(em) || AUTH_RE.test(em)) { if (++this.errStreak >= 2) { this.errStreak = 0; this.failover(em); } }
          } else this.errStreak = 0;
        } else if (m.role === "user") {
          const c = typeof m.content === "string" ? m.content : (m.content || []).map((x) => x.text || "").join(" ");
          this.log(`▶ ${short(c, 300)}`);
        }
        this.textBuf = ""; break;
      }
      case "tool_execution_start": { if (this.run) this.run.tools++; const a = r.args || {}; this.log(`⚙ ${r.toolName}: ${short(a.command ?? a.path ?? a.action ?? a.task ?? JSON.stringify(a), 240)}`); break; }
      case "tool_execution_end": if (r.isError) this.log(`  ✖ ${r.toolName} failed`); break;
      case "compaction_start": this.log("… compacting"); break;
      case "auto_retry_start": this.log(`↻ retry: ${short(r.errorMessage, 200)}`); break;
      case "auto_retry_end": if (r.success === false && (QUOTA_RE.test(r.finalError || "") || AUTH_RE.test(r.finalError || ""))) this.failover(String(r.finalError)); break;
    }
    this.save();
  }

  failover(errMsg) {
    if (!this.curModel || Date.now() - this.lastSwitch < 120000) return;
    const prov = this.curModel.split("/")[0];
    const mins = /quota|usage limit|insufficient|balance|credit|payment|\b402\b|exceeded/i.test(errMsg) ? 90 : 20;
    const CD = join(HOME, ".fleet", "model-cooldown.json");
    let cd = {}; try { cd = JSON.parse(readFileSync(CD, "utf8")); } catch {}
    cd[prov] = new Date(Date.now() + mins * 60e3).toISOString(); try { writeFileSync(CD, JSON.stringify(cd)); } catch {}
    try { cp.execFileSync("bash", [join(HOME, "fleet/remote/pi-config.sh"), "--subagents-only"], { encoding: "utf8", timeout: 10000 }); } catch {}
    let next = null;
    let m = null;
    let candidate = this.curModel;
    const tried = new Set([this.curModel]);
    for (let attempt = 0; attempt < 10; attempt++) {
      let candidateNext = null;
      try {
        candidateNext = cp.execFileSync("bash", [
          join(HOME, "fleet/remote/pick-model.sh"),
          this.p.role === "hub" ? "hub" : this.p.role,
          this.name,
          "--next",
          candidate
        ], { encoding: "utf8", timeout: 20000 }).trim();
      } catch {}
      if (!candidateNext || tried.has(candidateNext)) break;
      tried.add(candidateNext);
      candidate = candidateNext;
      const [p2, ...rest] = candidateNext.split("/");
      m = modelRuntime.getModel(p2, rest.join("/"));
      if (m) {
        next = candidateNext;
        break;
      }
      this.log(`ℹ failover candidate ${candidateNext} not registered in runtime; checking next`);
    }

    if (!next || !m) {
      const failMsg = `[failover] Lane ${this.name} (${this.curModel}) failed over on ${prov} (${short(errMsg, 120)}) but no registered candidate is available in rotation. Task/review halted with no verdict.`;
      this.log(`✖ ${failMsg}`);
      this.state.stuck = `failover failed: no registered model available (${short(errMsg, 100)})`;
      this.save();
      try {
        const port = this.p?.env?.FLEET_INBOX_PORT || process.env.FLEET_INBOX_PORT || "7777";
        const payload = JSON.stringify({ to: "coord", from_lane: this.name, text: failMsg });
        cp.execFileSync("curl", ["-s", "-m", "10", "-X", "POST", "-H", "content-type: application/json", "--data-binary", payload, `http://localhost:${port}/msg`], { timeout: 15000 });
      } catch (e) {
        this.log(`✖ failover alert delivery failed: ${e}`);
      }
      als.run(this.ctx, () => this.session?.abort().catch(() => {}));
      return;
    }

    this.lastSwitch = Date.now(); const from = this.curModel;
    als.run(this.ctx, () => this.session.setModel(m).then(() => {
      this.curModel = next; this.state.model = next;
      this.ctx.parentProvider = next.split("/")[0];
      if (this.ctx?.env) this.ctx.env.FLEET_MODEL = next;
      try { writeFileSync(join(LD, `${this.name}.model`), next + "\n"); } catch {}
      this.save();
      this.log(`⇄ ${from} failed (${short(errMsg, 140)}); ${prov} cooling ${mins} min; switched to ${next}`);
      setTimeout(() => this.queue(`[fleet] Your model ${from} stopped answering (${short(errMsg, 160)}). You are now on ${next}. Continue exactly where you left off.`), 3000);
    }).catch((e) => this.log(`✖ setModel: ${e}`)));
  }

  listen() {
    try { unlinkSync(this.SOCK); } catch {}
    this.server = net.createServer((c) => {
      let b = "";
      c.on("data", (d) => {
        b += d; let i;
        while ((i = b.indexOf("\n")) >= 0) {
          const line = b.slice(0, i); b = b.slice(i + 1);
          let cmd; try { cmd = JSON.parse(line); } catch { c.write(JSON.stringify({ ok: false, error: "bad json" }) + "\n"); continue; }
          if (cmd.type === "abort") als.run(this.ctx, () => this.session?.abort().catch(() => {}));
          else if (cmd.type === "steer") this.queue(String(cmd.message), "steer");
          else if (cmd.type === "prompt") this.queue(String(cmd.message), "followUp");
          else if (cmd.type === "state") { c.write(JSON.stringify(this.state) + "\n"); continue; }
          else { c.write(JSON.stringify({ ok: false, error: "type: prompt|steer|abort|state" }) + "\n"); continue; }
          c.write(JSON.stringify({ ok: true, busy: this.state.busy }) + "\n");
        }
      });
      c.on("error", () => {});
    });
    this.server.listen(this.SOCK);
  }

  async stop(why) {
    this.log(`--- stopping (${why})`);
    try { this.server?.close(); unlinkSync(this.SOCK); } catch {}
    try { this.unsub?.(); } catch {}
    // abort can wait on a long tool call; give it 5 s, then dispose regardless (systemd stop budget is 40 s for ALL lanes)
    if (this.session) {
      try { await Promise.race([als.run(this.ctx, () => this.session.abort()), new Promise((r) => setTimeout(r, 5000))]); } catch {}

      // TELL THE EXTENSIONS BEFORE INVALIDATING THEIR CONTEXT. `session.dispose()` marks every
      // extension's ctx stale (its own error says so) but does NOT emit `session_shutdown` - only the
      // SDK's AgentSessionRuntime does that, and this host drives the session directly. So an extension
      // with background work (pi-chaos-relay holds a WebSocket plus a typing keep-alive) kept running
      // after a lane restart and then called into the dead ctx: 165 uncaughtExceptions in this host's
      // log on 2026-10-11, and Paul's symptom was the relay silently losing its interactivity - no
      // typing indicators, no notices - after any restart. Emitting the event first lets the extension
      // stop its socket, requeue in-flight messages and hand its state to the replacement, which is
      // exactly what the extension's own session_shutdown handler is written to do.
      try {
        // The PUBLIC ExtensionRunner API instead of a package internal (mwg-train-xyem). Importing
        // "@earendil-works/pi-coding-agent/dist/core/extensions/runner.js" throws ERR_PACKAGE_PATH_NOT_EXPORTED
        // against pi 0.87.1, whose exports map is {".", "./client", "./experimental/plugin", "./rpc-entry"}, so
        // every stop logged the warning below and no extension cleanup ever ran. The helper this replaced was
        // just: if (runner.hasHandlers("session_shutdown")) await runner.emit(event) - and both `hasHandlers`
        // and `emit` are prototype methods of the ExtensionRunner class the package DOES export, so the same
        // two calls need no internal path and cannot break when the dist layout moves again.
        const runner = this.session.extensionRunner;
        if (runner && runner.hasHandlers?.("session_shutdown")) {
          // BOUNDED (fleet-tuss0): an extension's shutdown handler held a project-vm restart for ~3 min while a
          // `muse serve` it had spawned spun at 100% CPU; the lane came back the moment that process was killed.
          const t0 = Date.now();
          const done = await Promise.race([runner.emit({ type: "session_shutdown", reason: why || "dispose" }).then(() => true), new Promise((r) => setTimeout(() => r(false), 10000))]);
          if (!done) this.log(`⚠ extension session_shutdown still running after 10 s; disposing anyway`);
          else if (Date.now() - t0 > 2000) this.log(`extension session_shutdown took ${Date.now() - t0} ms`);
        }
      } catch (e) {
        // An SDK upgrade could move that path. Degrade to the old behaviour loudly rather than
        // throwing here (a stop must always complete), and say what is lost.
        this.log(`⚠ could not emit session_shutdown to extensions (${e}): a background extension may keep running with a stale ctx`);
      }
      { const t0 = Date.now(); try { this.session.dispose(); } catch {} if (Date.now() - t0 > 2000) this.log(`dispose took ${Date.now() - t0} ms`); }
    }
    this.session = null; this.state.busy = false; this.state.host_pid = null; this.state.pid = null; this.save();
  }
}

const confLanes = () => readdirSync(LD).filter((f) => f.endsWith(".conf")).map((f) => f.slice(0, -5));
async function startLane(name) {
  if (lanes.has(name)) return `${name} already running`;
  try { unlinkSync(join(LD, `${name}.stop`)); } catch {}
  const l = new Lane(name); lanes.set(name, l);
  try { await l.start(); hlog(`started ${name}`); return `started ${name}`; }
  catch (e) {
    hlog(`start ${name} failed: ${e?.stack || e}`); l.log(`✖ start failed: ${short(e?.message || e, 300)}`);
    // fleet-18ax8: A FAILED START MUST STOP PUBLISHING A SESSION IT DOES NOT HAVE. lanes.delete removed the lane
    // from the map but left <lane>.state.json saying host_pid/pid are the LIVE host's, so status.mjs read the lane
    // as running AND pi_alive - and the watchdog needs pi_alive === false to see it, so a start failure was
    // invisible. The crash case was never affected: there the recorded pid is dead, so status.mjs's own
    // `st.host_pid && alive(st.host_pid)` already rejected the file. This is the one case it cannot catch by
    // itself, because the host it names is alive: this lane just has no session on it. Same three fields the
    // clean shutdown path clears below - one implementation, two callers.
    l.state.busy = false; l.state.host_pid = null; l.state.pid = null; l.save();
    lanes.delete(name); return `start ${name} failed: ${e?.message || e}`;
  }
}
async function stopLane(name, why, mark = true) {
  const l = lanes.get(name); if (mark) writeFileSync(join(LD, `${name}.stop`), "");
  if (!l) return `${name} not running`;
  await l.stop(why); lanes.delete(name); return `stopped ${name}`;
}

// host control socket
try { unlinkSync(HOST_SOCK); } catch {}
net.createServer((c) => {
  let b = "";
  c.on("data", async (d) => {
    b += d; const i = b.indexOf("\n"); if (i < 0) return;
    let cmd; try { cmd = JSON.parse(b.slice(0, i)); } catch { c.end(JSON.stringify({ ok: false, error: "bad json" }) + "\n"); return; }
    const lane = String(cmd.lane || ""), reason = String(cmd.reason || "");
    let out;
    if (cmd.cmd === "list") out = [...lanes.values()].map((l) => ({ lane: l.name, busy: l.state.busy, model: l.state.model, since: l.state.since }));
    else if (!/^[a-z0-9][a-z0-9-]{0,40}$/.test(lane)) out = "bad lane";
    else if (cmd.cmd === "start") out = await startLane(lane);
    else if (cmd.cmd === "stop") out = await stopLane(lane, reason || "stop");
    else if (cmd.cmd === "restart" || cmd.cmd === "fresh") { await stopLane(lane, cmd.cmd, false); out = await startLane(lane); }
    else out = "cmd: start|stop|restart|fresh|list";
    c.end(JSON.stringify({ ok: true, out }) + "\n");
  });
  c.on("error", () => {});
}).listen(HOST_SOCK);

let shuttingDown = false;
async function shutdown(sig) {
  if (shuttingDown) return; shuttingDown = true; hlog(`${sig}: stopping ${lanes.size} lane(s)`);
  await Promise.all([...lanes.keys()].map((n) => stopLane(n, sig, false)));
  try { unlinkSync(HOST_SOCK); } catch {}
  process.exit(0);
}
process.on("SIGTERM", () => shutdown("SIGTERM")); process.on("SIGINT", () => shutdown("SIGINT"));

hlog(`sdk-host up pid ${process.pid}`);
// boot: every configured lane that isn't stopped, one at a time (bounded startup peak)
const ONLY = process.env.FLEET_SDK_ONLY ? process.env.FLEET_SDK_ONLY.split(",") : null;   // testing: host just these lanes
for (const n of confLanes()) if (!existsSync(join(LD, `${n}.stop`)) && (!ONLY || ONLY.includes(n))) await startLane(n);

#!/usr/bin/env node
// remote/runner-host.mjs — Multi-Harness Lane Host (Fleet v2 Phase 2B).
//
// Runs any pluggable AgentRunner (`codex-cli`, `claude-code`, `gemini-cli`, `pi-rpc`) behind the
// EXACT same per-lane contract as `lane-host.mjs` and `sdk-host/host.mjs`:
//   - ~/.fleet/lanes/<lane>.sock        (JSON lines: prompt | steer | abort | state)
//   - ~/.fleet/lanes/<lane>.state.json  ({ lane, pid, host, runner, model, busy, turns, ... })
//   - ~/.fleet/lanes/<lane>.events.log  (readable timestamped event stream)
//   - ~/.fleet/lanes/<lane>.turns.jsonl (per-turn duration, tool calls, tokens, cost)
//
// Usage:
//   LANE_MSG="..." FLEET_WORKDIR=/path FLEET_MODEL=... node remote/runner-host.mjs <lane> <runner>
import net from "node:net";
import { appendFileSync, writeFileSync, readFileSync, statSync, renameSync, unlinkSync, existsSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";
import { RUNNERS, executeRunnerStep } from "./runners/index.mjs";

const lane = process.argv[2];
const runnerName = (process.argv[3] || process.env.FLEET_RUNNER || "pi-rpc").toLowerCase();
if (!lane || !RUNNERS[runnerName]) {
  console.error(`usage: runner-host.mjs <lane> <${Object.keys(RUNNERS).join("|")}>`);
  process.exit(2);
}

const LD = join(homedir(), ".fleet", "lanes");
mkdirSync(LD, { recursive: true });
const LOG = join(LD, `${lane}.events.log`);
const STATE = join(LD, `${lane}.state.json`);
const SOCK = join(LD, `${lane}.sock`);
const TURNS = join(LD, `${lane}.turns.jsonl`);

const ts = () => new Date().toISOString().slice(11, 19);
function log(line) {
  try { if (statSync(LOG).size > 5e6) renameSync(LOG, LOG + ".1"); } catch {}
  try { appendFileSync(LOG, `${ts()} ${line}\n`); } catch {}
}

const state = {
  lane,
  pid: process.pid,
  host_pid: process.pid,
  host: `runner:${runnerName}`,
  runner: runnerName,
  model: process.env.FLEET_MODEL || "",
  busy: false,
  since: new Date().toISOString(),
  last_event_at: null,
  turn_start_at: null,
  last_turn_at: null,
  turns: 0,
};

function saveState() {
  try { writeFileSync(STATE + ".tmp", JSON.stringify(state)); renameSync(STATE + ".tmp", STATE); } catch {}
}

const queue = [];
let activeAbort = null;
const workdir = process.env.FLEET_LANE_CWD || process.env.FLEET_WORKDIR || process.cwd();
const contextPackPath = process.env.FLEET_CONTEXT_PACK || "";
const promptFile = join(LD, `${lane}.prompt.md`);
const systemPreamble = existsSync(promptFile) ? readFileSync(promptFile, "utf8").slice(0, 12000) : "";

async function drain() {
  if (state.busy || !queue.length) return;
  const nextMsg = queue.shift();
  state.busy = true;
  state.turns++;
  state.turn_start_at = new Date().toISOString();
  state.last_event_at = state.turn_start_at;
  saveState();

  const fullPrompt = state.turns === 1 && systemPreamble
    ? `${systemPreamble}\n\n---\n\n${nextMsg}`
    : nextMsg;

  log(`▶ turn ${state.turns} (${runnerName}): ${nextMsg.replace(/\s+/g, " ").slice(0, 180)}`);
  let aborted = false;
  activeAbort = () => { aborted = true; };

  const res = await executeRunnerStep(runnerName, {
    workdir,
    prompt: fullPrompt,
    model: state.model,
    contextPackPath: state.turns === 1 ? contextPackPath : "",
    maxMinutes: Number(process.env.FLEET_RUNNER_MAX_MIN || 45),
  }, (ev) => {
    state.last_event_at = new Date().toISOString();
    if (ev.type === "tool_start") log(`⚙ tool: ${ev.tool}${ev.detail ? ` (${String(ev.detail).slice(0, 80)})` : ""}`);
    else if (ev.type === "error") log(`✖ ${ev.message}`);
    else if (ev.type === "text" && ev.text) log(`💬 ${String(ev.text).replace(/\s+/g, " ").slice(0, 240)}`);
  });

  activeAbort = null;
  state.busy = false;
  state.turn_start_at = null;
  state.last_turn_at = new Date().toISOString();
  state.last_event_at = state.last_turn_at;
  saveState();

  const turnRec = {
    at: state.last_turn_at,
    wall_s: Math.round(res.durationMs / 1000),
    runner: runnerName,
    model: state.model || runnerName,
    tool_calls: res.stats.toolCalls,
    in_tokens: res.stats.input,
    out_tokens: res.stats.output,
    cache_read: res.stats.cacheRead,
    cost_usd: res.stats.costUsd,
    ok: res.ok && !aborted,
    exit_code: res.exitCode,
  };
  try { appendFileSync(TURNS, JSON.stringify(turnRec) + "\n"); } catch {}
  log(`${res.ok ? "✔" : "✖"} turn ${state.turns} finished in ${turnRec.wall_s}s (tools=${turnRec.tool_calls}, rc=${res.exitCode})`);
  if (res.stderr && !res.ok) log(`stderr: ${res.stderr.slice(0, 300)}`);

  if (queue.length) setImmediate(drain);
}

// Control socket matching lane-host.mjs
try { unlinkSync(SOCK); } catch {}
const server = net.createServer((conn) => {
  let buf = "";
  conn.on("data", (d) => {
    buf += d.toString("utf8");
    let nl;
    while ((nl = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (!line) continue;
      let cmd;
      try { cmd = JSON.parse(line); } catch { conn.write(JSON.stringify({ ok: false, error: "bad json" }) + "\n"); continue; }
      if (cmd.type === "state") {
        conn.write(JSON.stringify({ ok: true, state }) + "\n");
      } else if (cmd.type === "prompt" || cmd.type === "steer") {
        if (cmd.type === "steer") queue.unshift(String(cmd.message || ""));
        else queue.push(String(cmd.message || ""));
        conn.write(JSON.stringify({ ok: true, queued: queue.length }) + "\n");
        drain();
      } else if (cmd.type === "abort") {
        if (activeAbort) activeAbort();
        queue.length = 0;
        conn.write(JSON.stringify({ ok: true }) + "\n");
      } else {
        conn.write(JSON.stringify({ ok: false, error: `unknown type ${cmd.type}` }) + "\n");
      }
    }
  });
});

server.listen(SOCK, () => {
  saveState();
  log(`--- lane ${lane} started on runner-host (${runnerName}, pid ${process.pid})`);
  if (process.env.LANE_MSG) {
    queue.push(process.env.LANE_MSG);
    drain();
  }
});

const shutdown = () => {
  try { server.close(); } catch {}
  try { unlinkSync(SOCK); } catch {}
  process.exit(0);
};
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);

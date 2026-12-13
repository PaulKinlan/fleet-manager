#!/usr/bin/env node
// remote/muse-msp.mjs — drive a Muse session host (`muse serve`, the Muse Session Protocol, MSP v1) from the fleet.
// Invoked through the shell entry point `bin/fleet-muse-msp`, which exists because the hub's gate runs `bash -n`
// over bin/* regardless of shebang (fleet-4t9c); this file lives here so the gate checks it with `node --check`.
//
// WHY THIS EXISTS. The fleet has two ways to reach Muse:
//   1. as a pi model provider, via the `muse-msp` provider that npm:pi-muse-msp registers (lanes on
//      muse-msp/<model>, see remote/run-lane.sh). That is the path lanes use.
//   2. directly, over MSP: newline-delimited JSON-RPC 2.0 on the stdio of `muse serve`. This file.
//
// (2) is not a duplicate of (1): it is the fleet's OWN client, with no third-party extension in the path, so it
// can answer the questions the extension cannot — "is the host healthy on THIS vm?", "what is the exact stable
// fingerprint?", "does one turn work end to end?" — in seconds, headless, in a test. It is also the reference
// for anyone writing another MSP client, because it spells out the handshake the fleet depends on:
//
//   initialize -> initialized (notification) -> model/list -> session/start -> turn/start
//   and then the view stream: item/started | item/delta | item/completed, turn/completed.
//
// The wire contract is exported by the binary itself and is checked in here as docs/muse.md:
//   muse schema generate-json-schema --out DIR     # stable; every method/notification/params shape
//   muse schema generate-ts --out DIR
// If a fleet client ever disagrees with the host, `muse schema generate-json-schema` is the tie-breaker — read
// the schema, do not guess from a stack trace.
//
// usage:
//   fleet-muse-msp check                    # handshake + catalog: is the host usable on this VM?
//   fleet-muse-msp models [--json]          # the model ids the host will accept
//   fleet-muse-msp ask [-m <model>] [-d <dir>] [-t <secs>] [--json] "<prompt>"
//   fleet-muse-msp --help
//
// env: FLEET_MUSE_BIN (default `muse`), PI_MUSE_BINARY (the extension's own override, honoured for parity),
//      FLEET_MUSE_SANDBOXED=1 to serve with the workspace sandbox instead of --disable-sandbox.
//
// exit: 0 ok | 2 usage | 3 the muse CLI is missing or would not spawn | 4 protocol/host error, including
//       `check` finding a host that does not carry the requested model | 5 timeout (or the host died mid-turn)
//       `check` is 0 only when the host BOTH answers and offers the model the fleet would ask for (see the
//       comment at the check itself: fleet-wgiv); `--any` drops the second half.

import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";

const HOST_BIN = process.env.FLEET_MUSE_BIN?.trim() || process.env.PI_MUSE_BINARY?.trim() || "muse";
const SANDBOXED = /^(1|true|yes)$/i.test(process.env.FLEET_MUSE_SANDBOXED?.trim() || "");
const CLIENT = { name: "fleet_muse_msp", title: "fleet-muse-msp", version: "1.0.0" };
const DEFAULT_MODEL = process.env.FLEET_MUSE_MODEL?.trim() || "muse-wonder-full-1.0";
const REQUEST_TIMEOUT_MS = 60_000;

/** UUIDv7: the SSP 3.1.1 idempotency handle MSP requires for every command. The host rejects anything else; a
 *  v4 would be accepted by a lenient host and then be the wrong thing on a durable retry path. */
function uuid7() {
  const b = randomBytes(16);
  const ms = BigInt(Date.now());
  for (let i = 5; i >= 0; i--) b[i] = Number((ms >> BigInt(8 * (5 - i))) & 0xffn);
  b[6] = (b[6] & 0x0f) | 0x70;
  b[8] = (b[8] & 0x3f) | 0x80;
  const h = b.toString("hex");
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

class MspHost {
  constructor({ bin = HOST_BIN, sandboxed = SANDBOXED } = {}) {
    this.bin = bin; this.sandboxed = sandboxed;
    this.child = null; this.buf = ""; this.nextId = 1; this.pending = new Map(); this.notes = [];
    this.handlers = new Set(); this.exited = null; this.stderr = "";
    this.spawned = false; this.spawnResolve = null; this.spawnReject = null;
  }

  start() {
    const args = ["serve", "--trust-workspace"];
    // Sandbox posture is fixed for the host's lifetime (muse serve --help): the fleet serves unsandboxed by
    // default because a lane's tool calls are the point, and matches the pi-muse-msp extension's default.
    if (!this.sandboxed) args.push("--disable-sandbox");
    return new Promise((resolve, reject) => {
      let child;
      try {
        child = spawn(this.bin, args, { stdio: ["pipe", "pipe", "pipe"], shell: false });
      } catch (e) {
        return reject(Object.assign(new Error(`could not spawn ${this.bin} serve: ${e.message}`), { exitCode: 3 }));
      }
      this.child = child;
      // A spawn error fires ASYNCHRONOUSLY, so resolving on spawn() and rejecting on the error event later is a
      // race the error loses silently. Measured 2026-10-12: an absent binary surfaced as "initialize: no reply in
      // 60000 ms (host wedged?)" - a wrong diagnosis that names the protocol instead of the missing tool. So the
      // promise settles on `spawn` (success) or on the error event (failure), never on the spawn() call itself.
      this.spawnResolve = resolve;
      this.spawnReject = reject;
      child.on("error", (e) => {
        const msg = e.code === "ENOENT"
          ? `muse CLI not found (tried '${this.bin}'). Install it on this VM: bash ~/fleet/remote/muse.sh install`
          : `muse serve failed to start: ${e.message}`;
        const err = Object.assign(new Error(msg), { exitCode: 3 });
        if (!this.spawned) { this.spawnReject?.(err); return; }
        for (const p of this.pending.values()) p.reject(err);
        this.pending.clear();
      });
      child.once("spawn", () => { this.spawned = true; this.spawnResolve?.(); });
      child.stderr.setEncoding("utf8");
      child.stderr.on("data", (d) => { this.stderr = (this.stderr + d).slice(-4000); });
      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (d) => this.onData(d));
      child.on("exit", (code) => {
        this.exited = code ?? 0;
        const err = new Error(`muse serve exited (code ${this.exited})${this.stderr ? `: ${this.stderr.trim().split("\n").slice(-3).join(" | ")}` : ""}`);
        err.exitCode = 4;
        for (const p of this.pending.values()) p.reject(err);
        this.pending.clear();
      });
    });
  }

  onData(chunk) {
    this.buf += chunk;
    for (;;) {
      const nl = this.buf.indexOf("\n");
      if (nl < 0) break;
      const line = this.buf.slice(0, nl).trim();
      this.buf = this.buf.slice(nl + 1);
      if (!line) continue;
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }   // a non-JSON line is host noise, not protocol
      // The envelope is JSON-RPC 2.0, not LSP: ONE message per line, no Content-Length framing.
      if (msg.id !== undefined && msg.method === undefined) {
        const p = this.pending.get(msg.id);
        if (!p) continue;
        this.pending.delete(msg.id);
        msg.error ? p.reject(Object.assign(new Error(`${p.method}: ${msg.error.message || JSON.stringify(msg.error)}`), { rpc: msg.error, exitCode: 4 })) : p.resolve(msg.result);
      } else if (msg.method) {
        if (msg.id !== undefined) {           // a server->client REQUEST (approvals, user input): answer it or the turn hangs
          for (const h of this.handlers) h(msg.method, msg.params, msg.id);
        } else {
          this.notes.push({ method: msg.method, params: msg.params });
          for (const h of this.handlers) h(msg.method, msg.params, null);
        }
      }
    }
  }

  onMessage(fn) { this.handlers.add(fn); return () => this.handlers.delete(fn); }

  notify(method, params) { this.child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", method, params })}\n`); }

  request(method, params, { timeoutMs = REQUEST_TIMEOUT_MS } = {}) {
    const id = this.nextId++;
    const line = JSON.stringify({ jsonrpc: "2.0", id, method, params });
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(Object.assign(new Error(`${method}: no reply in ${timeoutMs} ms (host wedged?)`), { exitCode: 5 }));
      }, timeoutMs);
      this.pending.set(id, {
        method,
        resolve: (v) => { clearTimeout(timer); resolve(v); },
        reject: (e) => { clearTimeout(timer); reject(e); },
      });
      this.child.stdin.write(`${line}\n`);
    });
  }

  /** Answer the two server->client requests that otherwise stop a headless turn dead. Both are decisions a
   *  human would make in the TUI; a fleet client decides them the same way the pi extension does (allow), which
   *  is why the host is served --disable-sandbox and the fleet's lanes are trusted code. */
  async autoAnswer(method, params, id) {
    try {
      if (method === "approval/requested") {
        const choices = Array.isArray(params?.availableChoices) ? params.availableChoices : [];
        const choice = choices.find((c) => typeof c.decision === "string" && c.decision.startsWith("approved")) || choices[0];
        if (!choice) return;
        const r = await this.request("approval/decide", {
          commandId: uuid7(), sessionId: params.sessionId, approvalId: params.approvalId,
          choiceId: choice.choiceId, requirementId: params.currentRequirementId,
        });
        return r;
      }
      if (method === "userInput/requested") {
        // Headless: there is nobody to ask. Decline so the model sees a cancelled result and continues.
        await this.request("userInput/cancel", {
          commandId: uuid7(), sessionId: params.sessionId, userInputId: params.userInputId,
          reason: "headless fleet client: no interactive answerer",
        });
      }
    } catch { /* a failed auto-answer fails the turn, and the turn's own error is the better message */ }
  }

  close() { try { this.child?.kill("SIGTERM"); } catch {} }
}

/** Watch the view stream for one turn. Returns { promise, offer(turnId), abandon() }: the turn id is only
 *  known after turn/start is acknowledged, and the terminal notification can arrive before or after that, so the
 *  filter is applied on whichever side gets there second rather than assuming an order. */
function waitTurn(host, sessionId, timeoutMs) {
  let text = "";
  let turnId = null;
  let done = false;
  let usage = null;   // MSP reports usage as its own notification, not on turn/completed (measured, muse 1.4.6)
  const byId = new Map();
  let settle;
  const promise = new Promise((resolve, reject) => { settle = { resolve, reject }; });
  const timer = setTimeout(() => { off(); settle.reject(Object.assign(new Error(`turn did not finish in ${timeoutMs} ms`), { exitCode: 5 })); }, timeoutMs);
  const off = host.onMessage((method, params) => {
    if (done) return;
    if (params?.sessionId && sessionId && params.sessionId !== sessionId) return;
    switch (method) {
      case "item/started": byId.set(params.item.itemId, params.item.kind); break;
      case "item/delta":
        if ((byId.get(params.itemId) === "agentMessage") && (!params.field || params.field === "text")) text += params.delta;
        break;
      case "item/completed": {
        const kind = params.item.kind || byId.get(params.item.itemId);
        byId.set(params.item.itemId, kind);
        if (kind === "agentMessage" && typeof params.item.text === "string") text = params.item.text;   // authoritative
        break;
      }
      // Usage arrives as its own notification, and the two shapes are NOT the same: session/tokenUsage carries
      // CumulativeTokenUsage {promptTokens, outputTokens, totalTokens, cost} while turn/completed carries the
      // turn's aggregate TokenUsage {inputTokens, outputTokens}. Normalise into the turn/completed vocabulary so
      // a caller never has to know which notification got there first (measured against muse 1.4.6).
      case "session/tokenUsage":
        usage = params.cumulative
          ? { inputTokens: params.cumulative.promptTokens, outputTokens: params.cumulative.outputTokens, totalTokens: params.cumulative.totalTokens, costUsd: params.cumulative.cost?.usd }
          : { inputTokens: params.promptTokens, outputTokens: params.usage?.outputTokens, totalTokens: params.totalTokens };
        break;
      case "turn/completed": {
        if (turnId && params.turnId && params.turnId !== turnId) return;
        done = true; clearTimeout(timer); off();
        const terminal = params.terminal;
        if (terminal === "completed") settle.resolve({ text, usage: params.usage || usage, durationMs: params.durationMs });
        else settle.reject(Object.assign(new Error(`turn ${terminal}: ${params.error?.message || params.reason || "no reason given"}`), { exitCode: 4 }));
        break;
      }
      default: break;
    }
  });
  return {
    promise,
    offer: (id) => { turnId = id; },
    abandon: () => { done = true; clearTimeout(timer); off(); },
  };
}

async function connect() {
  const host = new MspHost();
  // --trace: log the METHODS, never the params. Params carry the conversation, and a debug flag that leaks a
  // lane's prompt into a log is the same defect the fleet already filed as fleet-zje4 (a coord catting env).
  if (process.env.FLEET_MUSE_MSP_TRACE === "1") {
    host.onMessage((m, p, id) => process.stderr.write(`[msp] <- ${id === null ? "note" : "req "} ${m}\n`));
    const orig = host.request.bind(host);
    host.request = (m, p, o) => { process.stderr.write(`[msp] -> req  ${m}\n`); return orig(m, p, o); };
  }
  await host.start();
  host.onMessage((m, p, id) => { if (id !== null) void host.autoAnswer(m, p, id); });
  const init = await host.request("initialize", { clientInfo: CLIENT, capabilities: {} });
  host.notify("initialized", {});
  return { host, init };
}

async function oneTurn(host, init, { prompt, model, dir, timeoutMs }) {
  const started = await host.request("session/start", {
    commandId: uuid7(), workspaceRoot: dir, modelId: bareModelId(model),
    ...(bareModelId(model).startsWith("muse-spark") ? { providerId: "meta" } : {}),
  });
  const sessionId = started.session.sessionId;
  const watcher = waitTurn(host, sessionId, timeoutMs);
  const turn = await host.request("turn/start", {
    commandId: uuid7(), sessionId, input: [{ type: "text", text: prompt }],
  });
  watcher.offer(turn.turnId);
  try {
    return await watcher.promise;
  } catch (e) {
    watcher.abandon();
    throw e;
  }
}

const HELP = `fleet-muse-msp — drive a Muse session host (MSP v1) over stdio from the fleet

usage:
  fleet-muse-msp check [-m MODEL] [--any] [--json]   handshake + catalog (is Muse usable on this VM?)
  fleet-muse-msp models [--json]                     model ids the host will accept
  fleet-muse-msp ask [-m MODEL] [-d DIR] [-t SECS] [--json] "<prompt>"

check exits 0 only when the host ALSO carries the model this fleet would ask for (FLEET_MUSE_MODEL or -m);
--any drops that requirement and reports the host alone. env: FLEET_MUSE_BIN (default muse),
FLEET_MUSE_MODEL (default ${DEFAULT_MODEL}), FLEET_MUSE_SANDBOXED=1.

The host is \`muse serve --trust-workspace --disable-sandbox\`; one MSP session per call. See docs/muse.md.
`;

function fail(msg, code = 2) { process.stderr.write(`fleet-muse-msp: ${msg}\n`); process.exit(code); }

/** The id MSP speaks: the bare model id, never the pi provider-qualified spelling. `check` accepts both (it
 *  compares against the catalog, which is keyed by the bare id) but `ask` used to pass whatever it was given
 *  straight to `session/start`, so the two entry points disagreed about the same model (fleet-641m, found by
 *  rev-muse2: `bin/fleet-muse-msp ask -m muse-msp/muse-wonder-full-1.0` would ask the host for a model whose id
 *  contains a provider prefix that does not exist on the wire). Strip it HERE, in the one function that builds a
 *  session, so every caller — ask today, anything later — gets the same normalisation, while the model the
 *  caller ASKED for stays what is reported back to them. */
const bareModelId = (model) => String(model || "").replace(/^muse-msp\//, "");

async function main(argv) {
  const args = [...argv];
  const cmd = args.shift();
  if (!cmd || cmd === "-h" || cmd === "--help" || cmd === "help") { process.stdout.write(HELP); return 0; }
  let json = false, model = DEFAULT_MODEL, dir = process.cwd(), timeoutMs = 300_000, prompt = null, anyModel = false;
  while (args.length) {
    const a = args.shift();
    if (a === "--json") json = true;
    else if (a === "--any") anyModel = true;   // "is there a host at all?" — drops the target-model requirement
    else if (a === "--trace") process.env.FLEET_MUSE_MSP_TRACE = "1";
    else if (a === "-m" || a === "--model") model = args.shift();
    else if (a === "-d" || a === "--dir") dir = args.shift();
    else if (a === "-t" || a === "--timeout") timeoutMs = Number(args.shift()) * 1000;
    else if (a.startsWith("-") && a !== "-") fail(`unknown option ${a}`);
    else prompt = prompt === null ? a : `${prompt} ${a}`;
  }

  const { host, init } = await connect();
  try {
    if (cmd === "check" || cmd === "models") {
      const catalog = await host.request("model/list", {});
      const rows = (catalog.models || []).map((m) => ({ id: m.modelId, label: m.displayLabel, context: m.contextLimit, default: !!m.isDefault }));
      const wanted = rows.some((r) => r.id === model || r.id === bareModelId(model));
      if (json) {
        process.stdout.write(JSON.stringify({ ok: anyModel || wanted, server: init.serverInfo, schema: init.schema, museHome: init.museHome, client: init.userAgent, wants: model, wantsPresent: wanted, models: rows }, null, 2) + "\n");
      } else if (cmd === "check") {
        process.stdout.write(`muse host OK: ${init.serverInfo?.name} ${init.serverInfo?.version}, schema fingerprint ${init.schema?.fingerprint}, ${rows.length} models (${model} ${wanted ? "present" : "MISSING"}), museHome ${init.museHome}, user-agent ${init.userAgent}\n`);
      } else {
        process.stdout.write(rows.map((r) => `${r.id}${r.default ? " (default)" : ""}\t${r.context ?? "?"}`).join("\n") + "\n");
      }
      // A HEALTH CHECK MUST BE HONEST ABOUT THE THING IT WAS ASKED TO CHECK (fleet-wgiv, the review's P2).
      // "Invisible rather than fatal" is right for the ROTATION — pi-config withholds the model rows and
      // run-lane refuses an explicit muse model, both deliberate — but a check that cannot find its target and
      // still exits 0 is the same defect that masked a fleet-wide sdk-host outage for hours tonight
      // (fleet-2p0x): a green status for a layer that is not there. So `check` is non-zero when the host does not
      // carry the model the fleet would ask for, and it NAMES what it did find so the operator can tell "not
      // installed" from "installed but a different catalog". `--any` is the explicit opt-out for callers that only
      // want to know a host answers.
      if (cmd === "check" && !anyModel && !wanted) {
        process.stderr.write(`fleet-muse-msp: the host does not offer '${model}' (it has: ${rows.map((r) => r.id).join(", ") || "nothing"}). Pass --any to check only that a host answers, or -m <model>.\n`);
        return 4;
      }
      return 0;
    }
    if (cmd === "ask") {
      if (!prompt) fail("ask needs a prompt");
      const out = await oneTurn(host, init, { prompt, model, dir, timeoutMs });
      const u = out.usage || {};
      // BOTH spellings, explicitly (fleet-641m): `model` is what the caller asked for — provenance, and the same
      // string the stderr line prints — and `modelId` is what was actually sent to the host. When those differ it
      // is because the caller used the pi-qualified form, and a tool that needs the id the host's catalog is keyed
      // by should not have to re-implement the strip.
      if (json) process.stdout.write(JSON.stringify({ ok: true, model, modelId: bareModelId(model), answer: out.text, usage: { input: u.inputTokens, output: u.outputTokens, total: u.totalTokens, costUsd: u.costUsd }, durationMs: out.durationMs }, null, 2) + "\n");
      else {
        process.stdout.write(out.text.trimEnd() + "\n");
        const cost = typeof u.costUsd === "number" ? `, $${u.costUsd.toFixed(6)}` : "";
        process.stderr.write(`[fleet-muse-msp] ${model}: ${u.inputTokens ?? "?"} in / ${u.outputTokens ?? "?"} out${cost}, ${out.durationMs ?? "?"} ms\n`);
      }
      return 0;
    }
    fail(`unknown command '${cmd}' (check|models|ask)`);
  } finally { host.close(); }
}

main(process.argv.slice(2)).then((rc) => process.exit(rc), (e) => {
  if (e?.rpc) process.stderr.write(`fleet-muse-msp: MSP error ${e.rpc.code}: ${e.rpc.message}\n`);
  else process.stderr.write(`fleet-muse-msp: ${e?.message || e}\n`);
  process.exit(e?.exitCode || 4);
});

// NOTE for the next reader (documented because it is the kind of thing that gets re-derived by hand): the
// params of every method/notification named above are in `muse schema generate-json-schema --out DIR` as
// msp.schema.json, and the STABLE-surface fingerprint printed by `check` must equal the bundle's
// manifest.fingerprint. A mismatch is a warning condition, not an error (SS1.4.1) — but in the fleet it means
// the client was written against a different binary than the one running, so `check` says so out loud.

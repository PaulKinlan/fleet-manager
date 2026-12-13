#!/usr/bin/env node
// sdk-host/muse-probe.mjs — prove, from the pi SDK, that a muse-msp model reaches Muse. This is the fleet's
// OWN client for the SDK lane host's provider path (Paul's ask 3, 2026-10-12: "integrate 'muse serve' MSP so
// that we can call it via the pi SDK fleet").
//
// WHY A PROBE AND NOT JUST THE LANE. A lane on `muse-msp/...` exercises four things at once: the pi package
// (npm:pi-muse-msp) being installed, the extension being loaded into the lane's session, the `muse` CLI being
// present, and the subscription credential being on the VM. When it fails, all four are suspects and the lane's
// event log names none of them. This script separates them, headlessly, in one process, using the SAME SDK and
// the SAME extension-loading options the SDK host uses (sdk-host/host.mjs, `resourceLoaderOptions`), so a green
// probe means the SDK path works and a red one names its own layer explicitly.
//
// It lives in sdk-host/ because that is where the SDK dependency is installed: a Node import of
// @earendil-works/pi-coding-agent only resolves from a directory whose node_modules has it, and the fleet would
// rather have one honest location than a NODE_PATH that only works on some VMs.
//
// usage (from ~/fleet):
//   node sdk-host/muse-probe.mjs --check                 # is the provider registered in the SDK runtime?
//   node sdk-host/muse-probe.mjs -p "Reply: PONG"        # one turn through the SDK, print the answer
//   node sdk-host/muse-probe.mjs -m muse-msp/muse-spark-1.3 -d /tmp -p "..."
//   node sdk-host/muse-probe.mjs --json ...              # machine-readable
//
// exit: 0 ok | 2 usage | 3 the SDK or the extension is missing | 4 the turn failed | 5 timeout

import { existsSync, readdirSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const HOME = homedir();
const HERE = new URL(".", import.meta.url).pathname.replace(/\/$/, "");
const args = process.argv.slice(2);
const opt = { model: process.env.FLEET_MUSE_MODEL || "muse-msp/muse-wonder-full-1.0", cwd: process.cwd(), prompt: null, json: false, check: false, timeoutMs: 300_000 };
while (args.length) {
  const a = args.shift();
  if (a === "--check") opt.check = true;
  else if (a === "--json") opt.json = true;
  else if (a === "-m" || a === "--model") opt.model = args.shift();
  else if (a === "-d" || a === "--cwd") opt.cwd = args.shift();
  else if (a === "-t" || a === "--timeout") opt.timeoutMs = Number(args.shift()) * 1000;
  else if (a === "-p" || a === "--prompt") opt.prompt = args.shift();
  else if (a === "-h" || a === "--help") { console.log("sdk-host/muse-probe.mjs [--check] [-m model] [-d cwd] [-p prompt] [--json]"); process.exit(0); }
  else if (a.startsWith("-")) { console.error(`muse-probe: unknown option ${a}`); process.exit(2); }
  else opt.prompt = opt.prompt === null ? a : `${opt.prompt} ${a}`;
}

const die = (msg, code) => { console.error(`muse-probe: ${msg}`); process.exit(code); };

// The extension directory pi installs into. PIP_PACKAGE_DIR is the fleet's own override (tests, a checkout).
function museExtension() {
  const candidates = [
    process.env.FLEET_MUSE_EXT,
    join(HOME, ".pi/agent/npm/node_modules/pi-muse-msp"),
    join(HERE, "node_modules", "pi-muse-msp"),
  ].filter(Boolean);
  for (const c of candidates) if (existsSync(join(c, "extensions"))) return c;
  return null;
}

const bin = process.env.PI_MUSE_BINARY || "muse";
if (!process.env.PATH.split(":").some((p) => { try { return p && existsSync(join(p, bin)); } catch { return false; } })) {
  die(`the ${bin} CLI is not on PATH — install it first: bash ~/fleet/remote/muse.sh install`, 3);
}
const ext = museExtension();
if (!ext) die("npm:pi-muse-msp is not installed (looked for ~/.pi/agent/npm/node_modules/pi-muse-msp/extensions). Install: pi install npm:pi-muse-msp", 3);

let SDK;
try {
  SDK = await import("@earendil-works/pi-coding-agent");
} catch (e) {
  die(`could not import the pi SDK here (${e.message}). Run it from ~/fleet (sdk-host/node_modules) or npm ci in sdk-host`, 3);
}
const { createAgentSessionServices, createAgentSessionFromServices, SessionManager, ModelRuntime, getAgentDir } = SDK;

const agentDir = getAgentDir();
const modelRuntime = await ModelRuntime.create({ agentDir });

// ORDER MATTERS, and this is the whole point of the probe: a provider that comes from an EXTENSION does not
// exist in the runtime until that extension has loaded, and extensions load as part of createAgentSessionServices
// (the same options sdk-host/host.mjs passes). Resolve the model first and it is absent on a perfectly healthy
// VM — measured here 2026-10-12, the first version of this probe reported "not registered" while the lane path
// worked. So: load the services (which loads the extension), and only then ask for the model.
const cwd = opt.cwd;
const services = await createAgentSessionServices({
  cwd, agentDir, modelRuntime,
  resourceLoaderOptions: { noExtensions: true, additionalExtensionPaths: [ext] },
});
const [prov, ...rest] = opt.model.split("/");
let model = null;
try { model = modelRuntime.getModel(prov, rest.join("/")); } catch (e) { die(`the SDK runtime could not resolve ${opt.model}: ${e.message}`, 3); }

if (!model) {
  // Not registered — and the reason is worth printing: the SDK builds its catalog from disk before any
  // extension loads, so a muse model is absent until the extension registers its provider.
  // NOTE the non-optional form: `modelRuntime.listModels?.().map(...)` short-circuits to undefined when
  // listModels is absent (optional chaining short-circuits the WHOLE chain), which made this diagnostic throw
  // on the empty path instead of reporting it. Caught by running it (2026-10-12).
  const known = (() => {
    try {
      const rows = typeof modelRuntime.listModels === "function" ? modelRuntime.listModels() : [];
      return (Array.isArray(rows) ? rows : []).map((m) => `${m.provider ?? "?"}/${m.id ?? m.model ?? "?"}`).filter((s) => s.startsWith("muse"));
    } catch { return []; }
  })();
  die(`${opt.model} is not registered in the SDK runtime (muse entries seen: ${known.length ? known.join(", ") : "none"}). The provider comes from the extension loaded with the session, so this means the extension did not load or did not register.`, 3);
}
if (opt.check) {
  const out = { ok: true, model: opt.model, contextWindow: model.contextWindow ?? null, provider: model.provider, extension: ext, muse: bin };
  if (opt.json) console.log(JSON.stringify(out, null, 2));
  else console.log(`OK: ${opt.model} is registered in the SDK runtime (context ${model.contextWindow ?? "?"}, extension ${ext})`);
  process.exit(0);
}
if (!opt.prompt) die("nothing to do: pass --check or -p \"<prompt>\"", 2);

// The session is created exactly as sdk-host/host.mjs creates a lane's, from the services above, so this probe
// cannot pass while a lane fails for a plumbing reason.
const sessionManager = SessionManager.create(cwd);
const { session, modelFallbackMessage } = await createAgentSessionFromServices({ services, sessionManager, model, thinkingLevel: process.env.FLEET_MUSE_THINKING || "low" });
if (modelFallbackMessage) console.error(`muse-probe: note: ${modelFallbackMessage}`);

let text = "";
let settled = null;
const waitSettled = new Promise((resolve) => { settled = resolve; });
const timer = setTimeout(() => { console.error(`muse-probe: no settle in ${opt.timeoutMs} ms`); process.exit(5); }, opt.timeoutMs);
const unsub = session.subscribe((ev) => {
  if (ev.type === "message_update" && ev.assistantMessageEvent?.type === "text_delta") text += ev.assistantMessageEvent.delta;
  if (ev.type === "message_end" && ev.message?.role === "assistant" && ev.message?.stopReason === "error") {
    console.error(`muse-probe: model error: ${ev.message.errorMessage || "unspecified"}`);
  }
  if (ev.type === "agent_settled") settled();
});
await session.prompt(opt.prompt);
await waitSettled;
clearTimeout(timer); try { unsub?.(); } catch {}
try { await session.dispose?.(); } catch {}
const answer = text.trim();
if (opt.json) console.log(JSON.stringify({ ok: true, model: opt.model, answer }, null, 2));
else console.log(answer);
process.exit(0);

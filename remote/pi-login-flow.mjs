#!/usr/bin/env node
// pi-login-flow.mjs — drive a pi subscription login (openai-codex, antigravity) for the dashboard, the way
// bin/claude-login-flow.py drives `claude auth login`. Paul, 2026-10-14: "I can't keep logging in, and Claude
// works". Before this, renewing Codex or Antigravity meant ssh to the hub, `pi`, `/login <provider>`.
//
// It calls the SAME login code pi's /login uses (pi-ai's openaiCodexOAuth, pi-antigravity's loginAntigravity)
// and saves through pi's own AuthStorage (proper-lockfile on ~/.pi/agent/auth.json), so a running lane that is
// refreshing at the same moment cannot clobber it, or be clobbered.
//
//   openai-codex: DEVICE CODE first — the page shows a short code, Paul types it at auth.openai.com/codex/device,
//                 nothing comes back. If the account has device login disabled, falls back to the browser flow:
//                 open the link, sign in, then paste the URL the browser lands on (http://localhost:1455/...).
//   antigravity:  browser flow: open the link, sign in with Google, paste the http://localhost:51121/... URL.
//
// Interface (identical in shape to claude-login-flow.py, so dashboard/logins.mjs drives both):
//   <dir>/state.json  {state, at, provider, url, user_code?, detail?}  — states: starting | waiting_device |
//                     waiting_code | exchanging | ok | error | expired | cancelled. Never holds a credential.
//   <dir>/code.txt    the pasted code / callback URL; read once and deleted at once.
import { readFileSync, writeFileSync, renameSync, unlinkSync, existsSync, mkdirSync, chmodSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";
import { pathToFileURL } from "node:url";

const args = Object.fromEntries(process.argv.slice(2).reduce((a, v, i, all) => (v.startsWith("--") ? [...a, [v.slice(2), all[i + 1]]] : a), []));
const PROVIDER = args.provider;
const DIR = args.dir || join(homedir(), ".fleet", "login");
const CODE_TIMEOUT = Number(args["unused-code-timeout"] || 900) * 1000;
const TOTAL_TIMEOUT = Number(args["total-timeout"] || 1800) * 1000;
const NM = process.env.FLEET_PI_NM || join(homedir(), ".pi", "agent", "npm", "node_modules");
const AUTH_PATH = process.env.FLEET_PI_AUTH || join(homedir(), ".pi", "agent", "auth.json");
const STATE = join(DIR, "state.json"), CODE = join(DIR, "code.txt");

let cur = { state: "starting", provider: PROVIDER, url: null };
function state(patch) {
  cur = { ...cur, ...patch, provider: PROVIDER, pid: process.pid, at: Date.now() / 1000 };
  const tmp = STATE + ".tmp";
  writeFileSync(tmp, JSON.stringify(cur), { mode: 0o600 });
  chmodSync(tmp, 0o600);
  renameSync(tmp, STATE);
}
// Error text from a provider can echo what we sent. Never let a token-shaped string reach state.json.
const scrub = (s) => String(s || "").replace(/(code|token|refresh|access)[=:"' ]+[A-Za-z0-9._\-\/+]{12,}/gi, "$1=[redacted]")
  .replace(/[A-Za-z0-9._\-]{60,}/g, "[redacted]").slice(0, 400);

const abort = new AbortController();
for (const sig of ["SIGTERM", "SIGINT"]) process.on(sig, () => { abort.abort(); state({ state: "cancelled", detail: null }); process.exit(0); });
const totalTimer = setTimeout(() => { abort.abort(); state({ state: "expired", detail: "the login ran too long and was cancelled; start again" }); process.exit(0); }, TOTAL_TIMEOUT);
totalTimer.unref();

// Wait for Paul's paste. A fresh wait per prompt, so a rejected paste can be retried in the same flow.
function waitForCode(message) {
  try { unlinkSync(CODE); } catch {}
  state({ state: "waiting_code", detail: message || null });
  const deadline = Date.now() + CODE_TIMEOUT;
  return new Promise((resolve, reject) => {
    const t = setInterval(() => {
      if (abort.signal.aborted) { clearInterval(t); return reject(new Error("Login cancelled")); }
      if (existsSync(CODE)) {
        let v = "";
        try { v = readFileSync(CODE, "utf8").trim(); } finally { try { unlinkSync(CODE); } catch {} }
        if (v) { clearInterval(t); state({ state: "exchanging", detail: "checking what you pasted" }); return resolve(v); }
      }
      if (Date.now() > deadline) { clearInterval(t); state({ state: "expired", detail: "nothing was pasted in time; start again" }); process.exit(0); }
    }, 500);
  });
}

async function loginCodex() {
  const mod = await import(pathToFileURL(join(NM, "@earendil-works/pi-coding-agent/node_modules/@earendil-works/pi-ai/dist/auth/oauth/openai-codex.js")).href);
  const oauth = mod.openaiCodexOAuth;
  const run = (method) => oauth.login({
    signal: abort.signal,
    prompt: async (p) => {
      if (p.type === "select") return method;
      return waitForCode(p.message ? `${p.message}` : null);
    },
    notify: (e) => {
      if (e.type === "device_code") state({ state: "waiting_device", url: e.verificationUri, user_code: e.userCode,
        detail: `Enter the code at the link. It is valid for ${Math.round((e.expiresInSeconds || 900) / 60)} min; this page finishes by itself.` });
      else if (e.type === "auth_url") state({ state: "waiting_code", url: e.url, user_code: null,
        detail: "Sign in, then copy the address your browser lands on (http://localhost:1455/auth/callback?...) — the page itself will not load — and paste it here." });
      else if (e.type === "progress") state({ detail: scrub(e.message) });
    },
  });
  if (args.method === "browser") return run("browser");
  try { return await run("device_code"); }
  catch (e) {
    if (abort.signal.aborted) throw e;
    // Device login is an account setting on ChatGPT (Security -> device code authorization). Without it the
    // device endpoint refuses: fall back to the browser flow instead of failing the renewal.
    if (cur.state === "waiting_device") throw e;          // the device flow ran and failed: report that
    state({ detail: `device login unavailable (${scrub(e.message)}); using browser login` });
    return run("browser");
  }
}

async function loginAntigravity() {
  const { createJiti } = await import(pathToFileURL(join(NM, "jiti/lib/jiti.mjs")).href);
  const jiti = createJiti(join(NM, "pi-antigravity/src/index.ts"));
  const mod = await jiti.import(join(NM, "pi-antigravity/src/auth/oauth.ts"));
  return mod.loginAntigravity({
    signal: abort.signal,
    onAuth: ({ url }) => state({ state: "waiting_code", url, user_code: null,
      detail: "Sign in with Google, then copy the address your browser lands on (http://localhost:51121/oauth-callback?...) — the page itself will not load — and paste it here." }),
    onPrompt: async ({ message }) => waitForCode(/^Invalid/.test(message || "") ? scrub(message) : cur.detail),
    onManualCodeInput: async () => waitForCode(cur.detail),
    onProgress: (m) => state({ detail: scrub(m) }),
  });
}

async function save(creds) {
  const { AuthStorage } = await import(pathToFileURL(join(NM, "@earendil-works/pi-coding-agent/dist/core/auth-storage.js")).href);
  const store = AuthStorage.create(AUTH_PATH);
  await store.modify(PROVIDER, async () => ({ type: "oauth", ...creds }));
  // Judge success by what is now on disk, not by what the provider said.
  const v = JSON.parse(readFileSync(AUTH_PATH, "utf8"))[PROVIDER] || {};
  if (!(v.type === "oauth" && v.access && v.refresh && v.refresh !== "hub-brokered" && Number(v.expires) > Date.now()))
    throw new Error("the login finished but auth.json does not hold a live credential");
}

async function main() {
  if (!["openai-codex", "antigravity"].includes(PROVIDER)) { console.error("usage: pi-login-flow.mjs --provider openai-codex|antigravity [--dir D] [--method browser]"); process.exit(2); }
  mkdirSync(DIR, { recursive: true });
  state({ state: "starting", url: null, user_code: null, detail: null });
  try {
    const creds = PROVIDER === "openai-codex" ? await loginCodex() : await loginAntigravity();
    state({ state: "exchanging", detail: "saving the new login" });
    await save(creds);
    state({ state: "ok", url: null, user_code: null, detail: "saved on the hub" });
    process.exit(0);
  } catch (e) {
    if (abort.signal.aborted) return;
    state({ state: "error", detail: scrub(e?.message || e) });
    process.exit(1);
  }
}
main();

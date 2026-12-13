// logins.mjs — the hub's shared subscription logins (the "lease" Paul renews), behind the dashboard.
//
// WHY: the hub is the only machine that holds and refreshes Paul's subscription logins; remote/auth-broker.sh
// then pushes ACCESS tokens (refresh token stripped) to every VM, because two machines refreshing one login
// log each other out. When a login finally expires the only way back was an interactive `claude auth login`
// over ssh. Paul, 2026-10-09: "Just make sure the UI to renew the lease via Claude login is built."
//
// It reports STATE, never credentials: an expiry, whether the credential carries a token, and — for the
// Claude flow — the OAuth URL Paul has to open plus the paste box. The login code in and out lives in a
// file the helper deletes as soon as it uses it.
import { readFileSync, existsSync, mkdirSync, writeFileSync, unlinkSync, openSync, closeSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";
import { execFile, spawn } from "node:child_process";

const HOME = homedir();
const DIR = join(HOME, ".fleet", "login");
const CLAUDE_CRED = join(HOME, ".claude", ".credentials.json");
const PI_AUTH = join(HOME, ".pi", "agent", "auth.json");
const HELPER = join(HOME, "fleet", "bin", "claude-login-flow.py");
// openai-codex and antigravity: pi's own OAuth, driven by the same code pi's /login runs (Paul, 2026-10-14).
const PI_HELPER = join(HOME, "fleet", "remote", "pi-login-flow.mjs");
// muse: the Meta device-code login behind `muse serve` (remote/muse-login-flow.mjs).
const MUSE_HELPER = join(HOME, "fleet", "remote", "muse-login-flow.mjs");
const MUSE_AUTH = join(HOME, ".config", "muse", "auth.json");
const MUSE_RECORD = join(HOME, ".fleet", "muse-login.json");
export const RENEWABLE = ["claude", "openai-codex", "muse"];   // antigravity removed 2026-11-14 (account disabled)
const BROKER = join(HOME, "fleet", "remote", "auth-broker.sh");

const readJson = (f, d) => { try { return JSON.parse(readFileSync(f, "utf8")); } catch { return d; } };
const flowState = () => readJson(join(DIR, "state.json"), { state: "idle" });

function alive(pid) { try { process.kill(pid, 0); return true; } catch { return false; } }

// What the broker can actually refresh, per provider. "expires_min" is minutes from now (negative = past).
export function status() {
  const now = Date.now();
  const out = { at: new Date().toISOString(), providers: {}, flow: flowState() };

  // Claude: the claude CLI's own credential file. expiresAt 0 is a SENTINEL meaning "unknown", and an
  // empty accessToken means there is no login at all — two different states, and the UI must not report
  // "expired 29,860,558 min ago", which is what the raw subtraction produced (seen on the dashboard).
  const cc = readJson(CLAUDE_CRED, null)?.claudeAiOauth;
  if (!cc) out.providers.claude = { present: false, ok: false, detail: "no credential file on the hub" };
  else {
    const exp = Number(cc.expiresAt || 0), rt = Number(cc.refreshTokenExpiresAt || 0);
    const hasToken = !!cc.accessToken;
    out.providers.claude = {
      present: true, ok: hasToken && exp > now, has_token: hasToken, refresh_token: !!cc.refreshToken,
      expires_at: exp || null, expires_min: exp ? Math.round((exp - now) / 60000) : null,
      refresh_expires_at: rt || null, refresh_expires_min: rt ? Math.round((rt - now) / 60000) : null,
      subscription: cc.subscriptionType || null,
      detail: !hasToken ? "the hub has no Claude login (the token was cleared or never set)"
        : exp > now ? `live for ${Math.round((exp - now) / 60000)} min`
        : "expired; the broker can refresh it if the refresh token is still valid",
      // The broker refreshes when expiresAt<=0 and the probe succeeds, so an expired access token is
      // recoverable while the REFRESH token is alive. Only that is a renewal-worthy failure.
      needs_login: !hasToken || (exp <= now && rt > 0 && rt <= now) || (exp <= now && !rt),
    };
  }

  // The providers pi holds itself (antigravity, openai-codex). These the hub refreshes rather than logging in.
  const auth = readJson(PI_AUTH, {});
  for (const p of ["openai-codex"]) {
    const v = auth[p];
    if (!v || v.type !== "oauth") { out.providers[p] = { present: false, ok: false, needs_login: true, detail: "not logged in on the hub" }; continue; }
    const exp = Number(v.expires || 0);
    // The hub must hold a REAL refresh token. The VMs' copies carry the placeholder "hub-brokered"; if the hub's
    // own entry ever carries it, nothing can refresh this login and it dies at the next expiry (2026-10-14:
    // exactly how Codex died). Say so instead of "live for 40 min".
    const stomped = !v.refresh || v.refresh === "hub-brokered";
    out.providers[p] = { present: true, ok: exp > now && !stomped, expires_at: exp, expires_min: Math.round((exp - now) / 60000),
      refresh_token: !stomped,
      detail: stomped ? "the hub has lost this login's refresh token, so it cannot renew itself; log in again"
        : exp > now ? `live for ${Math.round((exp - now) / 60000)} min; the hub refreshes it automatically`
        : "expired on the hub; the broker retries every 15 min",
      needs_login: stomped || exp < now - 30 * 60e3 };
  }
  // Muse: no expiry and no refresh token; "alive" is what the last real test turn said (remote/muse-fresh.sh).
  const md = readJson(MUSE_AUTH, null), rec = readJson(MUSE_RECORD, null);
  const hasTok = !!(md && (md.access_token || md.providers?.meta?.access_token));
  const age = rec?.at ? Math.round((now - Date.parse(rec.at)) / 60000) : null;
  out.providers.muse = { present: hasTok, has_token: hasTok, ok: hasTok && !!rec?.ok, expires_min: null, checked_min: age,
    detail: !hasTok ? "not logged in on the hub" : !rec ? "logged in; not tested yet"
      : rec.ok ? `test turn worked ${age} min ago; the broker shares it with the VMs` : `last test failed ${age} min ago: ${String(rec.detail || "").slice(0, 160)}`,
    needs_login: !hasTok || (rec && !rec.ok) };
  return out;
}

export function flowStatus() { return flowState(); }

// Start a renewal. One at a time: two concurrent OAuth flows would invalidate each other's state value.
export function start(provider = "claude") {
  if (!RENEWABLE.includes(provider)) return { ok: false, error: `cannot renew ${provider} here` };
  const cur = flowState();
  if (["starting", "waiting_code", "waiting_device", "exchanging"].includes(cur.state)) {
    const same = alive(Number(cur.pid || 0)) || Date.now() - Number(cur.at || 0) * 1000 < 3000;
    if (same && (cur.provider || "claude") === provider) return { ok: true, already: true, flow: cur };
    // A different provider's flow is still open: say so instead of handing back the wrong login (2026-12-13).
    if (same) return { ok: false, error: `a ${cur.provider || "claude"} login is still in progress; finish or cancel it first` };
  }
  mkdirSync(DIR, { recursive: true });
  try { unlinkSync(join(DIR, "code.txt")); } catch {}
  writeFileSync(join(DIR, "state.json"), JSON.stringify({ state: "starting", provider, at: Date.now() / 1000, url: null }));
  // Its own log file, so a failure to start is visible rather than swallowed by stdio:"ignore".
  const out = openSync(join(DIR, "helper.log"), "a");
  const child = provider === "muse"
    ? spawn(process.execPath, [MUSE_HELPER, "--dir", DIR, "--total-timeout", "1800"], { detached: true, stdio: ["ignore", out, out], cwd: HOME })
    : provider === "claude"
    ? spawn("python3", [HELPER, "--dir", DIR, "--unused-code-timeout", "900", "--total-timeout", "1800"],
      { detached: true, stdio: ["ignore", out, out], cwd: HOME })
    : spawn(process.execPath, [PI_HELPER, "--provider", provider, "--dir", DIR, "--unused-code-timeout", "900", "--total-timeout", "1800"],
      { detached: true, stdio: ["ignore", out, out], cwd: HOME });
  child.unref();
  closeSync(out);
  // Record the pid so the UI can tell "running" from "died silently".
  const st = flowState();
  writeFileSync(join(DIR, "state.json"), JSON.stringify({ ...st, provider: st.provider || provider, pid: child.pid }));
  return { ok: true, pid: child.pid, flow: flowState() };
}

export function submitCode(code) {
  const cur = flowState();
  const live = ["starting", "waiting_code", "exchanging"].includes(cur.state);
  if (cur.state === "waiting_device") return { ok: false, error: "nothing to paste for this one: enter the code shown at the link, and this page finishes by itself" };
  if (!live) return { ok: false, error: `no login in progress (state: ${cur.state})` };
  if (typeof code !== "string" || !code.trim()) return { ok: false, error: "paste the code from the browser page" };
  if (code.length > 4096 || /[\r\n]/.test(code.trim())) return { ok: false, error: "that does not look like a single code" };
  mkdirSync(DIR, { recursive: true });
  writeFileSync(join(DIR, "code.txt"), code.trim() + "\n", { mode: 0o600 });
  return { ok: true };
}

export function cancel() {
  const cur = flowState();
  try { unlinkSync(join(DIR, "code.txt")); } catch {}
  if (Number(cur.pid || 0) && alive(Number(cur.pid))) { try { process.kill(Number(cur.pid), "SIGTERM"); } catch {} }
  execFile("pkill", ["-f", "bin/claude-login-flow.py"], () => {});
  execFile("pkill", ["-f", "remote/pi-login-flow.mjs"], () => {});
  execFile("pkill", ["-f", "remote/muse-login-flow.mjs"], () => {});
  mkdirSync(DIR, { recursive: true });
  writeFileSync(join(DIR, "state.json"), JSON.stringify({ state: "cancelled", provider: cur.provider || null, at: Date.now() / 1000, url: null }));
  return { ok: true };
}

// After a successful login, hand the new credential to every VM (the broker's whole purpose).
export function broker() {
  return new Promise((resolve) => execFile("bash", [BROKER], { timeout: 300000, maxBuffer: 4 << 20 },
    (err, out, e) => resolve({ ok: !err, out: String(out || "").split("\n").filter((l) => /pushed|expired|failed|could not/.test(l)).slice(0, 20), err: String(e || err || "").slice(0, 300) })));
}

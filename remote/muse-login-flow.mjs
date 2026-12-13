#!/usr/bin/env node
// muse-login-flow.mjs --dir <dir> [--total-timeout <s>] — the hub's Muse login, driven from the dashboard
// on /secrets. Before this the only way was `muse login` in a shell on the hub, then `fleet auth-push`.
//
// `muse login` is a Meta account DEVICE-CODE flow and prints, without a TTY:
//     Open this page to sign in:\n  https://auth.meta.com/oauth/device/?code=XXXX-XXXX\n confirm this code matches:\n  XXXX-XXXX
// then waits for approval. This runs it with MUSE_AUTH_PATH pointing at a scratch file, so an abandoned or failed
// attempt never touches the live login (a Muse login has no refresh token: losing it requires logging in again).
// Only after the CLI exits 0 with a document carrying a session token is it installed at ~/.config/muse/auth.json
// (the previous one kept in ~/.fleet/backup/, 0600), then proved with one real turn (remote/muse-fresh.sh --check).
// The dashboard then runs the broker, which pushes it to the VMs.
//
// <dir>/state.json is the same contract as pi-login-flow.mjs: {state, provider, url, user_code, detail, at}
// states: starting | waiting_device | exchanging | ok | error | expired | cancelled. No token ever reaches it.
import { spawn, execFileSync } from "node:child_process";
import { readFileSync, writeFileSync, renameSync, mkdirSync, existsSync, copyFileSync, chmodSync, unlinkSync, statSync } from "node:fs";
import { join, dirname } from "node:path";
import { homedir } from "node:os";

const arg = (k, d) => { const i = process.argv.indexOf(k); return i > 0 ? process.argv[i + 1] : d; };
const DIR = arg("--dir", join(homedir(), ".fleet", "login"));
const TOTAL = Number(arg("--total-timeout", 1800)) * 1000;
const HOME = homedir();
const LIVE = process.env.MUSE_LIVE_AUTH || join(HOME, ".config", "muse", "auth.json");
const MUSE = process.env.MUSE_BIN || [join(HOME, ".local/bin/muse"), "/usr/local/bin/muse"].find((p) => existsSync(p)) || "muse";
const FRESH = process.env.MUSE_FRESH || join(HOME, "fleet/remote/muse-fresh.sh");
const NEW = join(DIR, "muse-auth.new.json");
// The launcher honours MUSE_AUTH_PATH; the binary resolves $XDG_CONFIG_HOME/muse. Point both at scratch.
const XDG = join(DIR, "muse-xdg"), XNEW = join(XDG, "muse", "auth.json");
mkdirSync(join(XDG, "muse"), { recursive: true });
for (const f of ["settings.json", "trust.json"]) try { copyFileSync(join(dirname(LIVE), f), join(XDG, "muse", f)); } catch {}

let cur = { state: "starting", provider: "muse", url: null, user_code: null, detail: null };
function state(p) {
  cur = { ...cur, ...p, at: Date.now() / 1000, pid: process.pid };
  writeFileSync(join(DIR, "state.json.tmp"), JSON.stringify(cur)); renameSync(join(DIR, "state.json.tmp"), join(DIR, "state.json"));
}
// CLI text can in principle echo a token; never let a long token-shaped string into state.json.
const scrub = (s) => String(s || "").replace(/[A-Za-z0-9._~+\/=-]{40,}/g, "[redacted]").replace(/\s+/g, " ").trim().slice(0, 300);
const token = (f) => { try { const d = JSON.parse(readFileSync(f, "utf8")); return d.access_token || d.providers?.meta?.access_token || null; } catch { return null; } };

state({});
for (const f of [NEW, XNEW]) try { unlinkSync(f); } catch {}
const liveMtime = existsSync(LIVE) ? statSync(LIVE).mtimeMs : 0;
const child = spawn(MUSE, ["login"], { env: { ...process.env, MUSE_AUTH_PATH: NEW, XDG_CONFIG_HOME: XDG, NO_COLOR: "1" }, stdio: ["ignore", "pipe", "pipe"], cwd: HOME, detached: true });   // own group: the launcher forks the binary
let out = "";
const onData = (b) => {
  out += b.toString();
  const url = out.match(/https:\/\/\S+/)?.[0];
  const code = out.match(/matches:\s*\n?\s*([A-Z0-9]{3,6}-[A-Z0-9]{3,6})/)?.[1] || url?.match(/code=([A-Z0-9-]+)/)?.[1] || null;
  if (url && cur.state !== "waiting_device") state({ state: "waiting_device", url, user_code: code, detail: "Approve the code in your browser while signed in to your Meta account; this page finishes by itself." });
};
child.stdout.on("data", onData); child.stderr.on("data", onData);
const stop = (st, detail) => { try { process.kill(-child.pid, "SIGTERM"); } catch { try { child.kill("SIGTERM"); } catch {} } for (const f of [NEW, XNEW]) try { unlinkSync(f); } catch {} state({ state: st, url: null, user_code: null, detail }); process.exit(0); };
for (const sig of ["SIGTERM", "SIGINT"]) process.on(sig, () => stop("cancelled", null));
setTimeout(() => stop("expired", "the login was not approved in time; start again"), TOTAL).unref();

child.on("exit", (rc) => {
  if (rc !== 0) return stop("error", `muse login exited ${rc}: ${scrub(out.split("\n").filter((l) => l.trim()).slice(-2).join(" "))}`);
  state({ state: "exchanging", detail: "approved; installing and testing the new login" });
  let installed = false;
  const got = [NEW, XNEW].find((f) => token(f));
  if (got) {
    if (existsSync(LIVE)) { const bk = join(HOME, ".fleet/backup"); mkdirSync(bk, { recursive: true }); const f = join(bk, `muse-auth-${new Date().toISOString().replace(/[:.]/g, "")}.json`); copyFileSync(LIVE, f); chmodSync(f, 0o600); }
    mkdirSync(dirname(LIVE), { recursive: true });
    copyFileSync(got, LIVE + ".tmp"); chmodSync(LIVE + ".tmp", 0o600); renameSync(LIVE + ".tmp", LIVE); for (const f of [NEW, XNEW]) try { unlinkSync(f); } catch {}
    installed = true;
  } else if (existsSync(LIVE) && statSync(LIVE).mtimeMs > liveMtime && token(LIVE)) installed = true;   // a CLI that ignored MUSE_AUTH_PATH wrote the live file itself
  if (!installed) return stop("error", "muse login finished but produced no session token");
  let ok = false, why = "";
  try { execFileSync("bash", [FRESH, "--check"], { timeout: 180e3, stdio: ["ignore", "pipe", "pipe"] }); ok = true; }
  catch (e) { why = scrub(String(e.stdout || "") + String(e.stderr || "")); }
  state(ok ? { state: "ok", url: null, user_code: null, detail: "saved on the hub and a test turn worked" }
    : { state: "error", url: null, user_code: null, detail: `saved, but the test turn failed: ${why || "see muse-fresh.sh --record"}` });
  process.exit(0);
});

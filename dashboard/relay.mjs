// Chat relay (chaos-relay) sessions and Telegram pairing, for Secrets & logins (Paul, 2026-12-12: "a way in the UI
// to reconnect my existing chaos sessions or to pair to a chat thread in telegram"). All relay work is done by
// remote/relay-admin.mjs, which never returns secrets; this module runs it and restarts the lanes that use a
// profile after it changes, so their extension reloads the new session/channel.
import { execFile, spawn } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";
const HOME = homedir();
const ADMIN = join(HOME, "fleet/remote/relay-admin.mjs");
const LANES = join(HOME, "fleet/remote/lanes.sh");

function run(args, stdin) {
  return new Promise((resolve) => {
    const p = execFile(process.execPath, [ADMIN, ...args], { timeout: 90000, maxBuffer: 4 << 20 }, (err, out) => {
      try { resolve(JSON.parse(String(out).trim().split("\n").pop())); }
      catch { resolve({ ok: false, error: (err && err.message) || "no answer from relay-admin" }); }
    });
    if (stdin != null) { p.stdin.end(stdin); } else p.stdin.end();
  });
}

let cache = null, cacheAt = 0, inflight = null;
export async function status(force = false) {
  if (!force && cache && Date.now() - cacheAt < 60000) return cache;
  if (!inflight) inflight = run(["status"]).then((r) => { cache = r; cacheAt = Date.now(); inflight = null; return r; });
  return inflight;
}

const NAME = /^[a-z0-9][a-z0-9_-]{0,63}$/i, ID = /^[0-9a-f-]{36}$/i;
function restartLanes(lanes) {
  for (const l of lanes || []) if (NAME.test(l)) spawn("bash", [LANES, "restart", l], { detached: true, stdio: "ignore" }).unref();
}
export async function op(b) {
  if (!NAME.test(b.profile || "")) return { ok: false, error: "bad profile" };
  const lanes = ((cache?.profiles || []).find((p) => p.profile === b.profile) || {}).lanes || [];
  let r;
  if (b.op === "reconnect") r = await run(["reconnect", b.profile]);
  else if (b.op === "pair") { if (!ID.test(b.channel || "")) return { ok: false, error: "bad channel" }; r = await run(["pair", b.profile, b.channel]); }
  else if (b.op === "fix-webhook") { if (!ID.test(b.channel || "")) return { ok: false, error: "bad channel" }; r = await run(["fix-webhook", b.profile, b.channel]); }
  else if (b.op === "add-telegram") r = await run(["add-telegram", b.profile], String(b.token || ""));
  else if (b.op === "device-link") return run(["device-link", b.profile]);
  else return { ok: false, error: "unknown op" };
  // A new session or channel id only reaches a running lane's extension on restart. A webhook fix needs none.
  if (r.ok && b.op !== "fix-webhook" && (b.op !== "pair" || r.replaced)) { restartLanes(lanes); r.restarted = lanes; }
  cache = null;
  return r;
}

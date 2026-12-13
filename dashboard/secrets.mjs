// secrets.mjs — the hub's view of the shared env vars / CLI tokens that `fleet env` replicates.
//
// Paul, 2026-10-09: "I need a way to manage tokens for things like npm publishing and other services
// that are CLIs". The mechanism already exists (bin/fleet-env on the hub -> remote/push-env.sh on each
// VM -> a marked block in ~/.fleet/env, which every lane, watchdog, check and hook sources). This module
// puts it behind the dashboard, and it obeys two rules:
//
//   1. A value is WRITE-ONLY. It is never read back out of the record, never logged, never sent to the
//      browser. The hub holds it at ~/.fleet/env-vars.json (0600); the UI shows name, purpose, scope,
//      when it was set and which VMs have it.
//   2. A token is a fact about a VM, not a promise. A var counts as "on" a VM only when that VM's inbox
//      reports it in ~/.fleet/env (GET /env there), not because the hub pushed it.
import { execFile } from "node:child_process";
import { readFileSync, existsSync, writeFileSync, mkdirSync, renameSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { homedir } from "node:os";

const HOME = homedir();
const REC = join(HOME, ".fleet", "env-vars.json");
const META = join(HOME, ".fleet", "env-meta.json");
// The script that does the work lives in THIS repo (../bin), not in ~/fleet: the server and the script
// ship together, so a preview or a worktree copy must use its own. Fall back to the installed path.
const HERE = dirname(fileURLToPath(import.meta.url));
const FLEET_ENV = existsSync(join(HERE, "..", "bin", "fleet-env"))
  ? join(HERE, "..", "bin", "fleet-env") : join(HOME, "fleet", "bin", "fleet-env");
const NAME_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;

// The CLIs and services this fleet actually runs. Kept small and honest: each entry says WHAT reads it.
// Anything else is allowed as a custom name, so this is a convenience, not a whitelist.
export const CATALOGUE = [
  ["NPM_TOKEN", "npm publish / npm install from a private registry", "node"],
  ["GH_TOKEN", "gh CLI and any git push over https on a VM", "gh"],
  ["GITHUB_TOKEN", "same, for tools that only read this name", "gh"],
  ["CLOUDFLARE_API_TOKEN", "wrangler (Cloudflare Workers, Pages, R2)", "wrangler"],
  ["DENO_DEPLOY_TOKEN", "deno deploy (deno task deploy)", "deno"],
  ["PYPI_TOKEN", "twine upload / uv publish to PyPI", "python"],
  ["CARGO_REGISTRY_TOKEN", "cargo publish", "rust"],
  ["DOCKER_TOKEN", "docker login / pushing images", "docker"],
  ["AWS_ACCESS_KEY_ID", "aws CLI: S3, IAM, etc. (pair it with the secret)", "aws"],
  ["AWS_SECRET_ACCESS_KEY", "the secret half of the AWS pair", "aws"],
  ["SLACK_WEBHOOK_URL", "posting to Slack from a lane or the watchdog", "http"],
  ["RESEND_API_KEY", "sending transactional email", "http"],
  ["SENTRY_AUTH_TOKEN", "uploading source maps to Sentry", "node"],
  ["STRIPE_SECRET_KEY", "Stripe API from a project", "http"],
];

const readJson = (f, d) => { try { return JSON.parse(readFileSync(f, "utf8")); } catch { return d; } };
const writeJson = (f, obj) => {
  mkdirSync(join(HOME, ".fleet"), { recursive: true });
  const tmp = `${f}.tmp`;
  writeFileSync(tmp, JSON.stringify(obj, null, 2) + "\n", { mode: 0o600 });
  renameSync(tmp, f);
};

export const names = () => Object.keys(readJson(REC, {}) || {});
const meta = (n) => (readJson(META, {}) || {})[n] || {};

function run(args, timeout = 300000) {
  return new Promise((resolve) => execFile(FLEET_ENV, args, { timeout, maxBuffer: 8 << 20 }, (err, out, e) =>
    resolve({ ok: !err, out: String(out || ""), err: String(e || err || "").trim() })));
}

// Set or remove one variable on the hub record and push it to its scoped VMs. Returns no values.
export async function setVar({ name, value, desc = "", scope = "all" }) {
  if (!NAME_RE.test(name || "")) return { ok: false, error: "name must be a shell-safe identifier (A-Z, 0-9, _)" };
  if (typeof value !== "string" || !value.trim()) return { ok: false, error: "value required" };
  if (/[\r\n]/.test(value)) return { ok: false, error: "value must be a single line" };
  const sc = Array.isArray(scope) ? scope.filter(Boolean).join(",") : String(scope || "all");
  if (!/^(all|[a-z0-9-]+(,[a-z0-9-]+)*)$/.test(sc)) return { ok: false, error: "bad scope" };
  const args = ["set", `${name}=${value}`, "--scope", sc];
  if (desc) args.push("--desc", String(desc).slice(0, 200));
  const r = await run(args);
  return { ok: r.ok, name, scope: sc, pushed: summarise(r.out), error: r.ok ? undefined : r.err.slice(0, 500) };
}

export async function unsetVar(name) {
  if (!NAME_RE.test(name || "")) return { ok: false, error: "bad name" };
  const r = await run(["unset", name]);
  return { ok: r.ok, name, pushed: summarise(r.out), error: r.ok ? undefined : r.err.slice(0, 500) };
}

export async function pushVars(vms = []) {
  const r = await run(["push", ...vms]);
  return { ok: r.ok, pushed: summarise(r.out), error: r.ok ? undefined : r.err.slice(0, 500) };
}

// "fleet-manager: wrote 2 variable(s)…" per VM -> {vm: "2 variables"} — never the values.
function summarise(out) {
  const res = {};
  for (const line of String(out || "").split("\n")) {
    const m = line.match(/^([a-z0-9-]+):\s*wrote (\d+) variable/);
    if (m) res[m[1]] = Number(m[2]);
    else { const f = line.match(/^([a-z0-9-]+):\s*FAILED/); if (f) res[f[1]] = "FAILED"; }
  }
  return res;
}

// The record as the UI sees it: names, purpose, scope, age — plus what each VM actually reports.
export function record(vms = []) {
  const vars = names().map((n) => {
    const m = meta(n);
    const scope = m.scope || "all";
    return {
      name: n, desc: m.desc || "", scope, at: m.at || null,
      vms: scope === "all" ? vms : scope.filter((v) => vms.includes(v)),
      // "unset on a VM" is the useful signal: scoped away, or pushed but not applied yet
    };
  });
  return { vars, catalogue: CATALOGUE.map(([name, desc, kind]) => ({ name, desc, kind })) };
}

export const exists = () => existsSync(REC);

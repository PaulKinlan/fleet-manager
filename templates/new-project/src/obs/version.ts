// src/obs/version.ts — WHAT IS SERVING.
//
// Paul's directive on `fleet-rs5x`: the health route must carry "all the version information, the client info
// and server information, commit version etc", and the COMMIT is the field that answers "is my landing
// actually serving". So this file exists to make the revision a fact the process reports about itself, in a
// shape something else can compare against what it deployed.
//
// The rule it enforces: the commit comes from the DEPLOYMENT, in a declared order, and when it cannot be
// resolved we say so (`commitSource: "unknown"`, `commit: ""`) rather than inventing one. A health route that
// reports a commit it made up is worse than one that reports none, because the field is exactly the one a
// deploy check trusts - so an unresolvable commit is a health FINDING (see `versionProblems`), not a blank.
//
// Measured on this fleet, 2026-10-13: `GIT_SHA` is what a lane's own tooling sets; `DENO_DEPLOYMENT_ID` is what
// Deno Deploy provides and `CF_PAGES_COMMIT_SHA` is what Cloudflare Pages provides. The template's host profile
// names the one its deploy actually sets (templates/hosts/*.md), because a health route that only works when
// somebody remembers an env var is a health route that lies in production.

/** Where a commit value came from. `unknown` is a first-class answer, not an error to paper over. */
export type CommitSource = "env" | "deployment" | "build" | "unknown";

/**
 * The order commit candidates are tried in. `env` is an operator's explicit intent (their deploy wrote it),
 * `deployment` is the host's own identifier - still authoritative, but it is an opaque id rather than a
 * revision, so it ranks below anything that names a git commit.
 */
export const COMMIT_SOURCES: readonly (readonly [string, CommitSource])[] = [
  ["GIT_SHA", "env"],
  ["GIT_COMMIT", "env"],
  ["COMMIT_SHA", "env"],
  ["SOURCE_VERSION", "env"],
  ["OBS_COMMIT", "env"],
  ["DENO_DEPLOYMENT_ID", "deployment"],
  ["CF_PAGES_COMMIT_SHA", "deployment"],
];

const BUILT_AT_KEYS: readonly string[] = [
  "OBS_BUILT_AT",
  "BUILT_AT",
  "BUILD_TIME",
];
const VERSION_KEYS: readonly string[] = [
  "OBS_VERSION",
  "APP_VERSION",
  "RELEASE",
];
const ENV_KEYS: readonly string[] = ["OBS_ENV", "DENO_ENV", "APP_ENV"];

export interface VersionInfo {
  /** The artefact's name, written into the repo by the scaffold (`{{PROJECT}}`). */
  readonly name: string;
  /** The app's semantic version. "0.0.0" when nobody has said, never absent: consumers can print it. */
  readonly version: string;
  /** The deployed revision. Empty ONLY when `commitSource` is "unknown" - never a placeholder string. */
  readonly commit: string;
  readonly commitSource: CommitSource;
  /**
   * WHICH key supplied the commit, e.g. "GIT_SHA", or null when nothing did. It is read from
   * `COMMIT_SOURCES`, never echoed from the environment, so it cannot carry a value an operator did not
   * declare here. `commitSource` names the class, and five keys all report `env` - which means the class
   * alone cannot answer the question the field exists for ("is this a stale env var or the artefact I just
   * deployed?"). The key is the actionable half of that answer, and it is additive: a consumer that only
   * wants the source keeps reading `commitSource`.
   */
  readonly commitKey: string | null;
  /** ISO timestamp of the build/deploy, when the deployment knows it. */
  readonly builtAt: string | null;
  /** How long ago that was, from the injected clock - the number a staleness check reads. */
  readonly ageMs: number | null;
}

export interface ServerInfo {
  /** For example "deno/2.9.7". The runtime the request is actually being served by. */
  readonly runtime: string;
  readonly os: string | null;
  readonly arch: string | null;
  /** "production" / "development" / "test": from the environment, and "unknown" when unset. */
  readonly env: string;
  readonly startedAt: string;
  readonly uptimeMs: number;
}

export interface ClientInfo {
  /** The requester's own User-Agent, truncated. Never another client's. */
  readonly userAgent: string | null;
  readonly acceptLanguage: string | null;
  /**
   * A short hash of the forwarded client address, not the address. An operator can tell two requests apart and
   * can see whether the address CHANGED, without this route becoming a log of who called it - and a health
   * route is public, so it must not echo an identifier that identifies anyone.
   */
  readonly addressHash: string | null;
}

export interface ReadinessCheck {
  readonly name: string;
  readonly ok: boolean;
  readonly detail?: string;
}

export interface VersionInputs {
  readonly name: string;
  readonly version?: string;
  readonly env: (name: string) => string | undefined;
  readonly now: number;
}

/** Trim, drop control characters, and bound the length: these strings are reported back to a caller. */
function clean(value: string | undefined, max = 128): string {
  if (typeof value !== "string") return "";
  // deno-lint-ignore no-control-regex
  return value.replace(/[\u0000-\u001f\u007f]/g, "").trim().slice(0, max);
}

/** Accept an ISO date or a unix timestamp in seconds or milliseconds. */
export function parseBuiltAt(raw: string | undefined): number | null {
  const value = clean(raw, 40);
  if (!value) return null;
  if (/^\d+$/.test(value)) {
    const n = Number(value);
    // A ten-digit number is seconds and a thirteen-digit one is milliseconds. Every other length is refused
    // rather than guessed: a wrong `builtAt` turns a staleness check into a random answer. That includes 11 and
    // 12 digits, which my first version folded into the millisecond branch - where they parse as a date in
    // 1970, i.e. a build that is always "stale" (review finding, fleet-rs5x round 3).
    if (value.length <= 10) return n * 1000;
    if (value.length === 13) return n;
    return null;
  }
  const parsed = Date.parse(value);
  return Number.isNaN(parsed) ? null : parsed;
}

export function resolveVersion(inputs: VersionInputs): VersionInfo {
  let commit = "";
  let commitSource: CommitSource = "unknown";
  let commitKey: string | null = null;
  for (const [key, source] of COMMIT_SOURCES) {
    const value = clean(inputs.env(key), 64);
    if (value) {
      commit = value;
      commitSource = source;
      commitKey = key;
      break;
    }
  }
  const builtAtMs = parseBuiltAt(
    BUILT_AT_KEYS.map((key) => inputs.env(key)).find((value) => clean(value)),
  );
  let version = clean(inputs.version, 32);
  if (!version) {
    for (const key of VERSION_KEYS) {
      version = clean(inputs.env(key), 32);
      if (version) break;
    }
  }
  return {
    name: clean(inputs.name, 64) || "unnamed",
    version: version || "0.0.0",
    commit,
    commitSource,
    commitKey,
    builtAt: builtAtMs === null ? null : new Date(builtAtMs).toISOString(),
    ageMs: builtAtMs === null ? null : Math.max(0, inputs.now - builtAtMs),
  };
}

/**
 * The machine-readable reasons the version facts are not good enough, in the same vocabulary as `gaps` so a
 * monitor has ONE list of reason tokens to know. Empty means the deploy is identifiable.
 *
 * Two deliberate narrowings, both learned by running this over the fleet's own suites:
 *
 *  * `maxAgeMs` of 0 (or undefined) means age is not judged. A project that has not configured a bound has not
 *    asked the question, and inventing one would flip healthy services to degraded on a Friday.
 *  * An ABSENT commit is only a finding when something says this is a deployment (`requireCommit`, which the
 *    runtime sets from `server.env === "production"`). In development and in a test run there is genuinely no
 *    revision to report, and a rule that called every fresh scaffold unhealthy would be a rule nobody keeps -
 *    while in production an unidentifiable deploy is exactly what a deploy check must catch. The commit field
 *    stays visible and empty either way; the difference is whether it is a FINDING.
 */
export function versionProblems(
  version: VersionInfo,
  maxAgeMs: number | undefined,
  requireCommit = false,
): string[] {
  const problems: string[] = [];
  if (!version.commit && requireCommit) problems.push("version:no-commit");
  if (maxAgeMs && version.ageMs !== null && version.ageMs > maxAgeMs) {
    problems.push("version:stale");
  }
  return problems;
}

export function serverInfo(inputs: {
  startedAt: number;
  now: number;
  env: (name: string) => string | undefined;
}): ServerInfo {
  let runtime = "unknown";
  let os: string | null = null;
  let arch: string | null = null;
  // Guarded because this module is also imported by a Deno.test() that runs in a worker: `Deno` is always
  // there in this template, but a report that claims "deno/undefined" is worse than one that admits not
  // knowing.
  const deno = (globalThis as {
    Deno?: {
      version?: { deno?: string };
      build?: { os?: string; arch?: string };
    };
  })
    .Deno;
  if (deno?.version?.deno) runtime = `deno/${deno.version.deno}`;
  if (deno?.build?.os) os = deno.build.os;
  if (deno?.build?.arch) arch = deno.build.arch;
  let env = "unknown";
  for (const key of ENV_KEYS) {
    const value = clean(inputs.env(key), 32);
    if (value) {
      env = value;
      break;
    }
  }
  return {
    runtime,
    os,
    arch,
    env,
    startedAt: new Date(inputs.startedAt).toISOString(),
    uptimeMs: Math.max(0, inputs.now - inputs.startedAt),
  };
}

/**
 * A SALTED short hash of the client address.
 *
 * The salt is not decoration. An unsalted SHA-256 of an IPv4 address protects nobody: there are only 2^32 of
 * them, so the digest can be reversed by enumeration in seconds, and the field would be an address with extra
 * steps. With a per-process salt the value still answers the two questions an operator actually has - "is this
 * the same caller as before" and "did the address change" - while the document cannot be turned back into an
 * address. `OBS_ADDRESS_SALT` makes correlation survive a restart; without it the salt is per process, and the
 * hash is deliberately NOT comparable across two instances.
 */
export function newAddressSalt(
  env: (name: string) => string | undefined,
): string {
  const configured = clean(env("OBS_ADDRESS_SALT"), 64);
  return configured || crypto.randomUUID();
}

export async function hashAddress(value: string, salt = ""): Promise<string> {
  const bytes = new TextEncoder().encode(`${salt}|${clean(value, 200)}`);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest).slice(0, 6)]
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

/** The requester's OWN request information, bounded. Nothing here comes from anywhere else. */
export async function clientInfo(
  req: Request,
  salt = "",
): Promise<ClientInfo> {
  const forwarded = req.headers.get("x-forwarded-for") ?? "";
  const address = forwarded.split(",")[0]?.trim() ?? "";
  return {
    userAgent: clean(req.headers.get("user-agent") ?? undefined, 160) || null,
    acceptLanguage:
      clean(req.headers.get("accept-language") ?? undefined, 64) || null,
    addressHash: address ? await hashAddress(address, salt) : null,
  };
}

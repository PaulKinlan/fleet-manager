// tests/unit/obs-version.test.ts — what /health says about WHAT IS SERVING (`fleet-rs5x`, Paul's directive:
// "all the version information, the client info and server information, commit version etc").
//
// Kept in its own file, with its own env readers and its own injected clock, so it asserts on the RESOLVER
// rather than on whatever the machine happens to have exported: docs/speed.md P1/P3 - a test that reads the
// machine's environment is a test that turns red for someone else.

import {
  clientInfo,
  COMMIT_SOURCES,
  hashAddress,
  newAddressSalt,
  parseBuiltAt,
  resolveVersion,
  serverInfo,
  versionProblems,
} from "../../src/obs/version.ts";
import { healthReport } from "../../src/obs/health.ts";
import { createStore } from "../../src/obs/store.ts";

function assert(ok: boolean, what: string, detail = ""): void {
  if (!ok) throw new Error(`${what}${detail ? ": " + detail : ""}`);
}

function assertEqual(actual: unknown, expected: unknown, what: string): void {
  if (actual !== expected) {
    throw new Error(
      `${what}: expected ${JSON.stringify(expected)}, got ${
        JSON.stringify(actual)
      }`,
    );
  }
}

const NOW = Date.parse("2026-10-13T12:00:00Z");
const envOf = (map: Record<string, string>) => (name: string) => map[name];

const resolve = (map: Record<string, string>, version?: string) =>
  resolveVersion({ name: "svc", version, env: envOf(map), now: NOW });

Deno.test("obs/version: the commit is read from the deployment, in a declared order", () => {
  assertEqual(resolve({ GIT_SHA: "abc1234" }).commit, "abc1234", "GIT_SHA");
  assertEqual(
    resolve({ GIT_SHA: "abc1234" }).commitSource,
    "env",
    "and its source",
  );
  // A deployment id is still authoritative, but it is not a revision, so it ranks BELOW anything that names a
  // commit: an operator who set GIT_SHA means GIT_SHA.
  const both = resolve({ DENO_DEPLOYMENT_ID: "dep-99", GIT_SHA: "abc1234" });
  assertEqual(both.commit, "abc1234", "an explicit commit wins over a host id");
  const host = resolve({ DENO_DEPLOYMENT_ID: "dep-99" });
  assertEqual(
    host.commit,
    "dep-99",
    "and the host id is used when it is all there is",
  );
  assertEqual(host.commitSource, "deployment", "with its own source");
  assertEqual(
    resolve({ CF_PAGES_COMMIT_SHA: "cafe" }).commit,
    "cafe",
    "Cloudflare Pages",
  );
  // Every key in the declared list is actually read: a list that drifts from the code is how a deploy ends up
  // unidentifiable while everybody believes it is wired. And each one must NAME ITSELF in `commitKey`, because
  // five keys all report the source `env` - so without the key, a monitor cannot tell which variable to fix.
  for (const [key, source] of COMMIT_SOURCES) {
    const one = resolve({ [key]: "value" });
    assertEqual(one.commit, "value", `${key} is read`);
    assertEqual(one.commitKey, key, `${key} names itself`);
    assertEqual(one.commitSource, source, `${key} reports its declared class`);
  }
});

Deno.test("obs/version: an unresolvable commit is REPORTED as unknown, never invented", () => {
  const unknown = resolve({});
  assertEqual(
    unknown.commitKey,
    null,
    "no key supplied it, and we say none did",
  );
  assertEqual(unknown.commit, "", "there is no commit to report");
  assertEqual(unknown.commitSource, "unknown", "and we say so");
  // Control characters are stripped and length is bounded: this string goes back out over HTTP.
  const hostile = resolve({ GIT_SHA: `bad\u0000\u0007sha${"x".repeat(200)}` });
  assert(!hostile.commit.includes("\u0000"), "no control characters survive");
  assert(
    hostile.commit.length <= 64,
    "and the value is bounded",
    String(hostile.commit.length),
  );
});

Deno.test("obs/version: a build time is parsed from ISO, seconds or milliseconds - and refused when ambiguous", () => {
  assertEqual(
    parseBuiltAt("2026-10-13T09:00:00Z"),
    Date.parse("2026-10-13T09:00:00Z"),
    "ISO",
  );
  assertEqual(
    parseBuiltAt("1791882000"),
    1791882000000,
    "unix seconds are seconds",
  );
  assertEqual(
    parseBuiltAt("1791882000000"),
    1791882000000,
    "milliseconds are milliseconds",
  );
  assertEqual(parseBuiltAt("not-a-date"), null, "nonsense is refused");
  assertEqual(parseBuiltAt(""), null, "and so is empty");
  // A fourteen-digit number could be either unit: guessing would turn a staleness check into a random answer.
  assertEqual(
    parseBuiltAt("17918820000000"),
    null,
    "an ambiguous length is refused",
  );
  assertEqual(
    resolve({ OBS_BUILT_AT: "2026-10-13T09:00:00Z" }).ageMs,
    NOW - Date.parse("2026-10-13T09:00:00Z"),
    "age",
  );
  assertEqual(resolve({}).ageMs, null, "no build time means no age");
});

Deno.test("obs/version: staleness is judged only against a configured bound, and absence only in a deployment", () => {
  const fresh = resolve({
    GIT_SHA: "abc1234",
    OBS_BUILT_AT: "2026-10-13T06:00:00Z",
  });
  const old = resolve({
    GIT_SHA: "abc1234",
    OBS_BUILT_AT: "2026-10-01T00:00:00Z",
  });
  assertEqual(versionProblems(fresh, 0).length, 0, "no bound, no judgement");
  assertEqual(
    versionProblems(fresh, 24 * 3600 * 1000).length,
    0,
    "inside the bound",
  );
  assertEqual(
    versionProblems(old, 24 * 3600 * 1000)[0],
    "version:stale",
    "outside it",
  );
  // The two narrowings, stated as tests so a later edit has to argue with them:
  assertEqual(
    versionProblems(resolve({}), 0).length,
    0,
    "a fresh checkout is not a finding",
  );
  assertEqual(
    versionProblems(resolve({}), 0, true)[0],
    "version:no-commit",
    "a deployment without a commit is",
  );
  // A stale build is a finding in ANY environment: the age is a fact, not a matter of intent.
  assertEqual(
    versionProblems(old, 1000, false)[0],
    "version:stale",
    "staleness needs no deployment flag",
  );
});

Deno.test("obs/version: the server block describes the process answering, not the machine's config", () => {
  const server = serverInfo({
    startedAt: NOW - 65_000,
    now: NOW,
    env: envOf({ OBS_ENV: "production" }),
  });
  assert(
    server.runtime.startsWith("deno/"),
    "the runtime names itself",
    server.runtime,
  );
  assertEqual(server.env, "production", "the environment");
  assertEqual(server.uptimeMs, 65_000, "uptime comes from the injected clock");
  assertEqual(
    server.startedAt,
    new Date(NOW - 65_000).toISOString(),
    "and the start is reported as ISO",
  );
  assertEqual(
    serverInfo({ startedAt: 0, now: 0, env: envOf({}) }).env,
    "unknown",
    "an unset environment is 'unknown', not a guess",
  );
});

Deno.test("obs/version: client info is the caller's own, bounded, and never the raw address", async () => {
  const info = await clientInfo(
    new Request("https://app.example.test/health", {
      headers: {
        "user-agent": "probe/1.0",
        "accept-language": "en-GB",
        "x-forwarded-for": "203.0.113.7, 10.0.0.1",
      },
    }),
  );
  assertEqual(info.userAgent, "probe/1.0", "the user agent");
  assertEqual(info.acceptLanguage, "en-GB", "the language");
  assert(!!info.addressHash, "an address hash exists when one was forwarded");
  assert(
    !JSON.stringify(info).includes("203.0.113.7"),
    "and the address itself is not in the output",
  );
  // The hash is stable (so two requests can be correlated) and short (so it is not a log of who called).
  assertEqual(
    info.addressHash,
    await hashAddress("203.0.113.7"),
    "the hash is deterministic",
  );
  assertEqual(info.addressHash!.length, 12, "and short");
  assert(
    (await hashAddress("203.0.113.8")) !== info.addressHash,
    "a different address hashes differently, or the field says nothing",
  );
  // A bare hash of an IPv4 address protects nobody - there are 2^32 of them, so the digest is enumerated back
  // in seconds - so the value is SALTED, and the salt is what makes the document uninvertible.
  assert(
    (await hashAddress("203.0.113.7", "salt-a")) !==
      (await hashAddress("203.0.113.7", "salt-b")),
    "two salts give two different hashes, which is the whole point of salting",
  );
  assertEqual(
    newAddressSalt(envOf({ OBS_ADDRESS_SALT: "deployment-salt" })),
    "deployment-salt",
    "a configured salt is used, so correlation can survive a restart",
  );
  const perProcess = newAddressSalt(envOf({}));
  assert(
    perProcess.length >= 32,
    "and without one the salt is a random per-process value",
    perProcess,
  );
  assert(
    newAddressSalt(envOf({})) !== perProcess,
    "which is different for a different process",
  );
  const bare = await clientInfo(new Request("https://app.example.test/health"));
  assertEqual(
    bare.userAgent,
    null,
    "no user agent is null, not an empty string",
  );
  assertEqual(bare.addressHash, null, "and so is no address");
  const long = await clientInfo(
    new Request("https://app.example.test/health", {
      headers: { "user-agent": "u".repeat(400) },
    }),
  );
  assertEqual(
    long.userAgent!.length,
    160,
    "a 400-character user agent is truncated",
  );
});

Deno.test("obs/health: the report carries the version facts, and reasons explain a degraded status", () => {
  const store = createStore({ maxEvents: 10, maxBytes: 10_000 }, () => NOW);
  const version = resolve({
    GIT_SHA: "abc1234",
    OBS_BUILT_AT: "2026-10-01T00:00:00Z",
  });
  const ok = healthReport(store, "web-service", {
    version,
    server: serverInfo({ startedAt: NOW, now: NOW, env: envOf({}) }),
    readiness: [{ name: "db", ok: true }],
  });
  assertEqual(ok.status, "ok", "nothing wrong");
  assertEqual(ok.reasons.length, 0, "no reasons");
  assertEqual(
    ok.version?.commit,
    "abc1234",
    "the version facts are in the document",
  );
  assertEqual(ok.readiness.ready, true, "and readiness");

  const stale = healthReport(store, "web-service", {
    version,
    commitMaxAgeMs: 24 * 3600 * 1000,
    requireCommit: true,
  });
  assertEqual(stale.status, "degraded", "a stale build is degraded");
  assert(
    stale.reasons.includes("version:stale"),
    "with the reason named",
    JSON.stringify(stale.reasons),
  );

  const unready = healthReport(store, "web-service", {
    version: resolve({}), // a fresh checkout: no commit, and not a deployment, so not a finding
    readiness: [{ name: "db", ok: false, detail: "refused" }],
  });
  assertEqual(unready.status, "degraded", "a failing dependency is degraded");
  assert(
    unready.reasons.includes("readiness:db"),
    "named",
    JSON.stringify(unready.reasons),
  );
  assertEqual(
    unready.reasons.includes("version:no-commit"),
    false,
    "while the absent commit is not a finding here",
  );
});

// tests/unit/obs-config.test.ts — the FAST tier for src/obs/config.ts.
//
// The config module is where the fleet's kind rules (`fleet-bopq`) become mechanical, so most of what this
// suite asserts is a REFUSAL. A refusal is the only kind of test that keeps a rule alive: the positive cases
// are all covered by the suites of the modules that consume the config.

import {
  ARTEFACT_KINDS,
  DEFAULT_CSP,
  isArtefactKind,
  ObservabilityError,
  resolveConfig,
} from "../../src/obs/config.ts";

function assertEqual(actual: unknown, expected: unknown, what: string): void {
  if (actual !== expected) {
    throw new Error(
      `${what}: expected ${JSON.stringify(expected)}, got ${
        JSON.stringify(actual)
      }`,
    );
  }
}

function assertRefuses(reason: string, fn: () => unknown, what: string): void {
  try {
    fn();
  } catch (error) {
    if (error instanceof ObservabilityError && error.reason === reason) return;
    throw new Error(
      `${what}: expected refusal '${reason}', got ${String(error)}`,
    );
  }
  throw new Error(`${what}: expected a refusal, but it was accepted`);
}

Deno.test("obs/config: every declared kind is accepted, an undeclared one is refused", () => {
  for (const kind of ARTEFACT_KINDS) {
    assertEqual(resolveConfig({ kind }).kind, kind, `resolveConfig(${kind})`);
    assertEqual(isArtefactKind(kind), true, `isArtefactKind(${kind})`);
  }
  assertEqual(
    isArtefactKind("microservice"),
    false,
    "isArtefactKind(microservice)",
  );
  assertRefuses(
    "unknown-kind",
    () => resolveConfig({ kind: "microservice" }),
    "unknown kind",
  );
});

Deno.test("obs/config: the default policy is minimally restrictive and needs no sink", () => {
  const config = resolveConfig({ kind: "web-service" });
  assertEqual(config.mode, "enforce", "default mode");
  assertEqual(config.delivery, "report-uri", "default delivery");
  assertEqual(config.nel, false, "NEL is off unless asked for");
  assertEqual(config.csp, DEFAULT_CSP, "default policy");
  assertEqual(config.reportSink, undefined, "no sink by default");
});

Deno.test("obs/config: a policy without default-src is refused", () => {
  // Without default-src every directive you forgot is unrestricted, which is the opposite of the point.
  assertRefuses(
    "csp-without-default-src",
    () =>
      resolveConfig({ kind: "web-service", csp: { "script-src": ["'self'"] } }),
    "policy with no default-src",
  );
});

Deno.test("obs/config: a wildcard source is refused rather than silently narrowed", () => {
  for (const source of ["*", "https:", "data:"]) {
    assertRefuses(
      "csp-wildcard-source",
      () =>
        resolveConfig({
          kind: "web-service",
          csp: { "default-src": ["'none'"], "img-src": [source] },
        }),
      `wildcard source ${source}`,
    );
  }
});

Deno.test("obs/config: an empty directive is refused (omit it instead)", () => {
  assertRefuses(
    "csp-empty-directive",
    () => resolveConfig({ kind: "web-service", csp: { "default-src": [] } }),
    "empty directive",
  );
});

Deno.test("obs/config: a reporting directive the app supplies itself is refused", () => {
  // Two reporting URLs is how one of them silently becomes unreachable. The sink is the module's job.
  for (const directive of ["report-uri", "report-to"]) {
    assertRefuses(
      "csp-reporting-directive-owned",
      () =>
        resolveConfig({
          kind: "web-service",
          csp: {
            "default-src": ["'none'"],
            [directive]: ["https://example.test/r"],
          },
        }),
      `${directive} supplied by the app`,
    );
  }
});

Deno.test("obs/config: a sink must be an absolute http(s) URL, and delivery without one is refused", () => {
  assertRefuses(
    "reportSink.url-not-absolute",
    () =>
      resolveConfig({ kind: "web-service", reportSink: { url: "/__reports" } }),
    "relative sink",
  );
  assertRefuses(
    "reportSink.url-not-absolute",
    () =>
      resolveConfig({ kind: "web-service", reportSink: { url: "not a url" } }),
    "unparseable sink",
  );
  assertRefuses(
    "reportSink.url-not-http",
    () =>
      resolveConfig({
        kind: "web-service",
        reportSink: { url: "ftp://example.test/r" },
      }),
    "non-http sink",
  );
  // The fail-closed case from fleet-bopq's "never pretend-working TODO URLs": a delivery mode was chosen and
  // there is no sink for it to name.
  assertRefuses(
    "report-sink-missing",
    () => resolveConfig({ kind: "web-service", delivery: "report-uri" }),
    "delivery with no sink",
  );
});

Deno.test("obs/config: NEL needs a sink, and the admin token has a floor", () => {
  assertRefuses(
    "nel-without-sink",
    () => resolveConfig({ kind: "web-service", nel: true }),
    "NEL with no sink",
  );
  assertRefuses(
    "admin-token-too-short",
    () => resolveConfig({ kind: "web-service", admin: { token: "short" } }),
    "short admin token",
  );
  // An empty token is legal at this layer: it means "the admin view is disabled", which `admin.ts` turns
  // into a 503 rather than an open door.
  assertEqual(
    resolveConfig({ kind: "web-service" }).admin.token,
    "",
    "empty token = disabled",
  );
});

Deno.test("obs/config: a sink with an https URL is accepted for every delivery mode", () => {
  for (const delivery of ["report-uri", "reporting-api", "both"] as const) {
    const url = "https://app.example.test/__reports";
    const config = resolveConfig({
      kind: "web-service",
      reportSink: { url },
      delivery,
    });
    assertEqual(config.delivery, delivery, `delivery ${delivery}`);
    assertEqual(config.reportSink?.url, url, `sink ${delivery}`);
  }
  assertRefuses(
    "unknown-delivery",
    () =>
      resolveConfig({
        kind: "web-service",
        reportSink: { url: "https://a.test/r" },
        delivery: "smoke-signal" as never,
      }),
    "unknown delivery",
  );
});

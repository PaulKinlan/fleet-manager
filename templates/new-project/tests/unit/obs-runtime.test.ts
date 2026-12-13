// tests/unit/obs-runtime.test.ts — the FAST tier for src/obs/runtime.ts and src/obs/health.ts.
//
// `fleet-bopq` splits artefacts three ways, and this suite is where the split is asserted: every kind gets
// the trace/health/store contract, only a web service gets the browser contract, and a library is inert
// unless the caller opts in.

import {
  assertWebService,
  createOptInRuntime,
  createRuntime,
} from "../../src/obs/runtime.ts";
import { ObservabilityError } from "../../src/obs/config.ts";

function assert(ok: boolean, what: string, detail = ""): void {
  if (!ok) throw new Error(`${what}${detail ? ": " + detail : ""}`);
}

function assertThrows(what: string, fn: () => unknown): ObservabilityError {
  try {
    fn();
  } catch (error) {
    if (error instanceof ObservabilityError) return error;
    throw new Error(
      `${what}: threw ${String(error)}, not an ObservabilityError`,
    );
  }
  throw new Error(`${what}: did not throw`);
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

Deno.test("obs/runtime: kind 'web-service' builds a runtime whose health is ok and honest", () => {
  const runtime = createRuntime({ kind: "web-service", now: () => 0 });
  runtime.trace("request", null).event("did.something", { n: 1 });
  runtime.trace("job", null).event("did.more", { n: 2 });
  const health = runtime.health();
  assertEqual(health.status, "ok", "status");
  assertEqual(health.kind, "web-service", "kind");
  assertEqual(health.store.events, 4, "start + event for each trace");
  assertEqual(health.store.maxEvents, 500, "limit is reported, not implied");
});

Deno.test("obs/runtime: every kind shares the trace/health contract (fleet-bopq)", () => {
  for (const kind of ["web-service", "non-web-service", "library"] as const) {
    const runtime = createRuntime({ kind, now: () => 0 });
    const trace = runtime.trace("job", null);
    trace.event("worker.tick", { queue: "reports" });
    trace.end();
    assertEqual(runtime.health().kind, kind, `${kind} health kind`);
    assertEqual(runtime.health().status, "ok", `${kind} status`);
    assertEqual(runtime.snapshot().events.length, 3, `${kind} events`);
  }
});

Deno.test("obs/runtime: a rejected report counts as a gap but does not degrade health", () => {
  // A public sink is meant to reject garbage; a monitor that goes red every time a stranger posts junk is a
  // monitor nobody reads.
  const runtime = createRuntime({ kind: "web-service", now: () => 0 });
  const result = runtime.ingestReport({
    contentType: "text/plain",
    body: "hello",
    receivedBy: "req-" + "a".repeat(32),
  });
  assertEqual(result.reason, "unsupported-content-type", "reason");
  assertEqual(runtime.health().status, "ok", "status stays ok");
  assertEqual(
    runtime.health().reports.rejected,
    1,
    "the rejection is still visible",
  );
  assert(
    (runtime.snapshot().gaps["report:unsupported-content-type"] ?? 0) === 1,
    "the gap is named",
    "gap",
  );
});

Deno.test("obs/runtime: evicting an event DOES degrade health - it lost data it was told to keep", () => {
  const runtime = createRuntime({
    kind: "web-service",
    now: () => 0,
    limits: { maxEvents: 2, maxBytes: 1_000_000 },
  });
  for (let i = 0; i < 10; i++) runtime.trace("request", null).event(`e${i}`);
  assertEqual(runtime.health().status, "degraded", "status");
  assert(
    (runtime.health().gaps["store:evicted-oldest"] ?? 0) > 0,
    "and the reason is reported",
    JSON.stringify(runtime.health().gaps),
  );
});

Deno.test("obs/runtime: a malformed inbound correlation id is replaced and the reason recorded", () => {
  const runtime = createRuntime({ kind: "web-service", now: () => 0 });
  const trace = runtime.trace("request", "../../etc/passwd");
  assert(
    trace.correlationId !== "../../etc/passwd",
    "the caller's value is not used",
  );
  assert(
    (runtime.snapshot().gaps["correlation:malformed"] ?? 0) === 1,
    "the rejection is counted",
  );
  const accepted = runtime.trace("request", trace.correlationId);
  assertEqual(
    accepted.correlationId,
    trace.correlationId,
    "a well-formed id continues the chain",
  );
});

Deno.test("obs/runtime: non-HTTP report ingestion uses the same collector and the same limits", () => {
  const runtime = createRuntime({
    kind: "non-web-service",
    now: () => 0,
    limits: { maxReportsPerPost: 1 },
  });
  const body = JSON.stringify([
    { type: "csp-violation", body: { "script-src": ["'none'"] } },
    { type: "csp-violation", body: { "script-src": ["'none'"] } },
  ]);
  const result = runtime.ingestReport({
    contentType: "application/reports+json",
    body,
    receivedBy: "job-" + "b".repeat(32),
  });
  // The same two payload types and the same batch bound as the HTTP path: a worker does not get a second,
  // laxer collector.
  assertEqual(result.accepted, 1, "accepted");
  assertEqual(result.truncated, 1, "truncated");
});

Deno.test("obs/runtime: a library is INERT unless the caller opts in", () => {
  assertEqual(
    createOptInRuntime("library", false),
    undefined,
    "no instrumentation by default",
  );
  const optedIn = createOptInRuntime("library", true);
  assert(optedIn !== undefined, "opting in produces a runtime");
  assertEqual(optedIn?.health().kind, "library", "kind");
  // A non-library kind is not gated this way: a service is instrumented because it IS a service.
  assert(
    createOptInRuntime("web-service", false) !== undefined,
    "a web service is always built",
  );
});

Deno.test("obs/runtime: an unknown kind is refused at construction, with a reason a caller can branch on", () => {
  for (const kind of ["microservice", "", "WEB-SERVICE"]) {
    let caught: unknown;
    try {
      createRuntime({ kind });
    } catch (error) {
      caught = error;
    }
    assert(
      caught instanceof ObservabilityError,
      `refused ${JSON.stringify(kind)}`,
    );
    assertEqual(
      (caught as ObservabilityError).reason,
      "unknown-kind",
      "reason",
    );
  }
});

Deno.test("obs/runtime: the browser contract is refused for every other kind, in the UNIT tier", () => {
  // The integration suite can only reach this refusal where the scaffold chose a non-web kind, so in the
  // template tree AND in a web-service scaffold it was never executed (review finding, fleet-rs5x). This calls
  // the single implementation `createObservabilityService` now uses, with the kind passed in, so the guard is
  // pinned wherever the suite runs.
  for (const kind of ["non-web-service", "library", "microservice"] as const) {
    const error = assertThrows(
      `kind ${kind}`,
      () => assertWebService(kind as Parameters<typeof assertWebService>[0]),
    );
    assertEqual(
      error.reason,
      "browser-headers-require-web-service",
      `${kind} is refused, and the reason is machine-readable`,
    );
  }
  // ... and the kind it exists for is accepted, so the test cannot pass by refusing everything.
  assertWebService("web-service");
});

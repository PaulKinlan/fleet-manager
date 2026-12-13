// tests/unit/obs-ids.test.ts — the FAST tier for src/obs/ids.ts.
//
// The assertion that matters is the last one: a value arriving from a client becomes a correlation id only
// if it is EXACTLY our format. Everything else is a rejection with a reason, because a correlation id ends up
// in a log line, in the admin page and in a response header.

import {
  adoptCorrelationId,
  isCorrelationId,
  newCorrelationId,
  scopeOf,
  traceParent,
} from "../../src/obs/ids.ts";

function assertEqual(actual: unknown, expected: unknown, what: string): void {
  if (actual !== expected) {
    throw new Error(
      `${what}: expected ${JSON.stringify(expected)}, got ${
        JSON.stringify(actual)
      }`,
    );
  }
}

Deno.test("obs/ids: an id is scoped, hex, and unique", () => {
  const seen = new Set<string>();
  for (const scope of ["request", "job", "report"] as const) {
    for (let i = 0; i < 50; i++) {
      const id = newCorrelationId(scope);
      assertEqual(isCorrelationId(id), true, `isCorrelationId(${id})`);
      assertEqual(scopeOf(id), scope, `scopeOf(${id})`);
      assertEqual(seen.has(id), false, "id is unique");
      seen.add(id);
    }
  }
  assertEqual(isCorrelationId("req-nothex"), false, "short id");
  assertEqual(isCorrelationId("req-" + "a".repeat(31)), false, "31 hex chars");
  assertEqual(isCorrelationId("xyz-" + "a".repeat(32)), false, "unknown scope");
  assertEqual(isCorrelationId(undefined), false, "undefined");
});

Deno.test("obs/ids: an absent inbound id mints one and does not claim it was adopted", () => {
  for (const value of [null, undefined, ""]) {
    const got = adoptCorrelationId(value, "request");
    assertEqual(got.adopted, false, `adopted for ${JSON.stringify(value)}`);
    assertEqual(got.rejected, undefined, "no rejection for an absent id");
    assertEqual(scopeOf(got.id), "request", "minted scope");
  }
});

Deno.test("obs/ids: only a well-formed id of the SAME scope is adopted", () => {
  const req = newCorrelationId("request");
  const same = adoptCorrelationId(req, "request");
  assertEqual(same.id, req, "same scope is adopted");
  assertEqual(same.adopted, true, "adopted flag");

  // A job id presented to a request scope is not a continuation, it is a caller claiming to be something it
  // is not - so it is replaced, and the reason is recorded.
  const crossed = adoptCorrelationId(req, "job");
  assertEqual(crossed.id === req, false, "cross-scope id is not adopted");
  assertEqual(crossed.rejected, "scope-mismatch", "cross-scope reason");
});

Deno.test("obs/ids: a malformed or foreign inbound id is replaced with a reason", () => {
  const cases: Array<[string, string]> = [
    ["../../etc/passwd", "malformed"],
    ["req-\n00000000000000000000000000000000", "malformed"],
    ["<script>alert(1)</script>", "malformed"],
    [
      "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
      "traceparent-not-adopted",
    ],
  ];
  for (const [value, reason] of cases) {
    const got = adoptCorrelationId(value, "request");
    assertEqual(got.rejected, reason, `reason for ${value}`);
    assertEqual(got.adopted, false, `adopted for ${value}`);
    // The replacement is always ours - the caller's string never reaches a log, a header or the store.
    assertEqual(isCorrelationId(got.id), true, `replacement for ${value}`);
    assertEqual(got.id === value, false, `no passthrough for ${value}`);
  }
});

Deno.test("obs/ids: a traceparent is produced for outbound calls and refuses a foreign id", () => {
  const id = newCorrelationId("request");
  const tp = traceParent(id);
  assertEqual(
    /^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/.test(tp),
    true,
    `traceparent shape: ${tp}`,
  );
  assertEqual(
    tp.includes(id.slice(4)),
    true,
    "trace id is derived from the correlation id",
  );
  assertEqual(traceParent(id, false).endsWith("-00"), true, "unsampled flag");
  let threw = false;
  try {
    traceParent("not-an-id");
  } catch {
    threw = true;
  }
  assertEqual(threw, true, "a foreign id cannot be turned into a traceparent");
});

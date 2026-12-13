// tests/unit/obs-store.test.ts — the FAST tier for src/obs/store.ts.
//
// The store is the system's memory and its budget, so this suite asserts on the three ways a store lies:
// it grows past its bound, it keeps a credential, or it loses an event without saying so.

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

Deno.test("obs/store: it timestamps from the injected clock, never the machine", () => {
  let t = 1_000;
  const store = createStore({ maxEvents: 10, maxBytes: 100_000 }, () => t);
  const first = store.record({ name: "a", correlationId: "req-1" });
  assertEqual(first.at, 1_000, "first event time");
  t = 5_000;
  const second = store.record({ name: "b", correlationId: "req-1" });
  assertEqual(second.at, 5_000, "second event time");
});

Deno.test("obs/store: it refuses an unnamed event (an unnamed event is not a trace)", () => {
  const store = createStore({ maxEvents: 10, maxBytes: 10_000 }, () => 0);
  let threw = false;
  try {
    store.record({ name: "", correlationId: "req-1" });
  } catch {
    threw = true;
  }
  assert(threw, "an empty name is refused");
});

Deno.test("obs/store: redaction happens ON WRITE, so no snapshot can contain it", () => {
  const store = createStore({ maxEvents: 50, maxBytes: 100_000 }, () => 0);
  store.record({
    name: "http.request",
    correlationId: "req-1",
    fields: {
      authorization: "Bearer abcdefghijklmnop",
      "x-api-key": "ghp_0123456789abcdefghijklmnopqrstuvwx",
      url: "https://app.example.test/cb?token=super-secret&page=1",
      safe: "visible",
    },
  });
  const serialised = JSON.stringify(store.snapshot());
  for (const secret of ["abcdefghijklmnop", "ghp_0123456789", "super-secret"]) {
    assert(
      !serialised.includes(secret),
      `the store never holds ${secret}`,
      serialised,
    );
  }
  assert(serialised.includes("visible"), "ordinary fields survive", serialised);
});

Deno.test("obs/store: it bounds by EVENT COUNT and evicts the oldest, counting the gap", () => {
  const store = createStore({ maxEvents: 3, maxBytes: 100_000 }, () => 0);
  for (let i = 0; i < 10; i++) {
    store.record({ name: `event-${i}`, correlationId: "req-1" });
  }
  const snap = store.snapshot();
  assertEqual(snap.events.length, 3, "held events");
  // The NEWEST survive: the newest events are the ones that explain the incident you are in.
  assertEqual(snap.events[2].name, "event-9", "newest event kept");
  assertEqual(
    snap.events[0].name,
    "event-7",
    "oldest kept is the third-newest",
  );
  // And a trace with a hole in it that does not say so is a lie.
  assertEqual(snap.gaps["store:evicted-oldest"], 7, "eviction count");
});

Deno.test("obs/store: it bounds by BYTES as well as by count", () => {
  const store = createStore({ maxEvents: 10_000, maxBytes: 4_000 }, () => 0);
  for (let i = 0; i < 200; i++) {
    store.record({
      name: `event-${i}`,
      correlationId: "req-1",
      fields: { blob: "x".repeat(200) },
    });
  }
  const snap = store.snapshot();
  assert(
    snap.bytes <= 4_000,
    "bytes stay inside the budget",
    `bytes ${snap.bytes}`,
  );
  assert(
    snap.events.length <= 10_000,
    "events stay inside the count budget",
    "count",
  );
  assert(
    (snap.gaps["store:evicted-oldest"] ?? 0) > 0,
    "evictions are counted",
    "gaps",
  );
});

Deno.test("obs/store: counters and gaps are separate ledgers", () => {
  const store = createStore({ maxEvents: 10, maxBytes: 10_000 }, () => 0);
  store.counter("reports.accepted");
  store.counter("reports.accepted");
  store.counter("reports.accepted.application/csp-report");
  store.gap("report:unsupported-content-type", 3);
  const snap = store.snapshot();
  assertEqual(snap.counters["reports.accepted"], 2, "counter");
  assertEqual(
    snap.counters["reports.accepted.application/csp-report"],
    1,
    "counter keyed by media type",
  );
  assertEqual(snap.gaps["report:unsupported-content-type"], 3, "gap");
  assertEqual(
    snap.counters["report:unsupported-content-type"],
    undefined,
    "gap is not a counter",
  );
  assertEqual(snap.gaps["reports.accepted"], undefined, "counter is not a gap");
});

Deno.test("obs/store: a snapshot is a COPY - later writes cannot rewrite history", () => {
  const store = createStore({ maxEvents: 10, maxBytes: 10_000 }, () => 0);
  store.record({ name: "before", correlationId: "req-1" });
  const snap = store.snapshot();
  store.record({ name: "after", correlationId: "req-1" });
  store.counter("requests.total");
  store.gap("report:invalid-json");
  assertEqual(snap.events.length, 1, "snapshot event count is frozen");
  assertEqual(
    snap.counters["requests.total"],
    undefined,
    "snapshot counters are frozen",
  );
  assertEqual(
    snap.gaps["report:invalid-json"],
    undefined,
    "snapshot gaps are frozen",
  );
});

Deno.test("obs/store: non-positive limits are refused (an unbounded store is a leak)", () => {
  for (
    const limits of [{ maxEvents: 0, maxBytes: 1 }, {
      maxEvents: 1,
      maxBytes: 0,
    }]
  ) {
    let threw = false;
    try {
      createStore(limits, () => 0);
    } catch {
      threw = true;
    }
    assert(threw, `refused ${JSON.stringify(limits)}`);
  }
});

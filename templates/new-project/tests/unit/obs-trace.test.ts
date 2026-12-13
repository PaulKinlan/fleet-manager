// tests/unit/obs-trace.test.ts — the FAST tier for src/obs/trace.ts.
//
// The point of a trace is reconstructability: every event of a unit of work carries the same correlation id,
// and a span says how long it took and whether it threw. Both are asserted against an injected clock, so the
// suite cannot go red because the machine was busy (docs/speed.md P3).

import { createStore } from "../../src/obs/store.ts";
import { startTrace } from "../../src/obs/trace.ts";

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

/**
 * The clock is EXPLICIT: it never advances on its own, so a duration assertion cannot depend on how many
 * times the code under test happened to read it. (Measured while writing this: a `tick()`-per-read clock
 * made the expected duration depend on the number of instrumentation calls, which is precisely the coupling
 * docs/speed.md P3 is about.)
 */
function fixture(): {
  store: ReturnType<typeof createStore>;
  now: () => number;
  advance: (ms: number) => void;
} {
  let t = 0;
  const store = createStore({ maxEvents: 100, maxBytes: 100_000 }, () => t);
  return {
    store,
    now: () => t,
    advance: (ms) => {
      t += ms;
    },
  };
}

Deno.test("obs/trace: every event of one unit of work carries one correlation id", () => {
  const { store, now } = fixture();
  const trace = startTrace(store, "job", null, now);
  trace.event("step.one", { n: 1 });
  trace.event("step.two", { n: 2 });
  trace.end({ reason: "done" });
  const names = store.snapshot().events.map((e) => e.name);
  assertEqual(
    names.join(","),
    "job.start,step.one,step.two,job.end",
    "event order",
  );
  for (const event of store.snapshot().events) {
    assertEqual(
      event.correlationId,
      trace.correlationId,
      `correlation id of ${event.name}`,
    );
  }
  assertEqual(trace.scope, "job", "scope");
  assert(/^job-[0-9a-f]{32}$/.test(trace.correlationId), "id shape");
});

Deno.test("obs/trace: a span records its duration from the injected clock, and the outcome", () => {
  const { store, now, advance } = fixture();
  const trace = startTrace(store, "request", null, now);
  const value = trace.span("work", { label: "x" }, () => {
    advance(25); // the work takes 25 ms, as far as the injected clock is concerned
    return 42;
  });
  assertEqual(value, 42, "the span returns the wrapped value");
  const span = store.snapshot().events.find((e) => e.name === "work");
  assert(span !== undefined, "the span was recorded");
  assertEqual(span?.fields.outcome, "ok", "outcome");
  assertEqual(
    span?.fields.durationMs,
    25,
    "duration comes from the injected clock",
  );
  assertEqual(span?.fields.label, "x", "span fields are kept");
});

Deno.test("obs/trace: a throwing span is recorded as an error AND still throws", () => {
  const { store, now } = fixture();
  const trace = startTrace(store, "job", null, now);
  let caught: unknown;
  try {
    trace.span("work", {}, () => {
      throw new RangeError("boom");
    });
  } catch (error) {
    caught = error;
  }
  assert(
    caught instanceof RangeError,
    "the error reaches the caller unchanged",
  );
  const span = store.snapshot().events.find((e) => e.name === "work");
  assertEqual(span?.fields.outcome, "error", "outcome");
  assertEqual(
    span?.fields.error,
    "RangeError: boom",
    "the error is in the trace",
  );
});

Deno.test("obs/trace: end is idempotent, so a double close cannot double-count", () => {
  const { store, now } = fixture();
  const trace = startTrace(store, "request", null, now);
  trace.end();
  trace.end();
  trace.end();
  const endings = store.snapshot().events.filter((e) =>
    e.name === "request.end"
  );
  assertEqual(endings.length, 1, "exactly one end event");
});

Deno.test("obs/trace: a supplied correlation id is used as given, so a chain can be continued", () => {
  const { store, now } = fixture();
  const id = "req-" + "a".repeat(32);
  const trace = startTrace(store, "request", id, now);
  assertEqual(trace.correlationId, id, "id continued");
  assertEqual(
    store.snapshot().events[0].correlationId,
    id,
    "first event carries it",
  );
});

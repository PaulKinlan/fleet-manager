// src/obs/store.ts — the bounded, redacted event store: the system's memory, and its budget.
//
// Two rules shape this file, and both come from the same incident class:
//
//  1. BOUNDED. An observability store that grows without limit is a memory leak with a nice name, and the
//     reaper on every fleet VM kills a job tree over its memory ceiling without asking
//     (`~/fleet/roles/common.md`, "The reaper is watching"). So the store holds at most `maxEvents` events
//     and at most `maxBytes` of serialised content, and it EVICTS THE OLDEST rather than refusing the
//     newest - the newest is the one that explains the incident you are in. Every eviction is counted as a
//     gap, because a trace with a hole in it that does not say so is a lie.
//
//  2. REDACTED ON WRITE. `record()` is the only way in, and it redacts (`./redact.ts`). There is no
//     `recordRaw`, deliberately: the moment one exists, some caller uses it, and it is the admin view that
//     serves the result.
//
// No clock of its own: `now` is injected, so a suite asserts on durations without asserting on the machine
// (docs/speed.md P3 - "a suite that asserts on the machine" is a defect as serious as a wrong test).

import { redact } from "./redact.ts";

export interface TraceEvent {
  readonly at: number;
  readonly name: string;
  readonly correlationId: string;
  readonly fields: Readonly<Record<string, unknown>>;
}

export interface StoreLimits {
  readonly maxEvents: number;
  readonly maxBytes: number;
}

export interface Snapshot {
  readonly events: readonly TraceEvent[];
  readonly counters: Readonly<Record<string, number>>;
  /** Everything the store could NOT keep: report rejections, truncations and evictions. Keyed by a stable
   * token, so the admin view can show "what is missing" rather than only "what arrived". */
  readonly gaps: Readonly<Record<string, number>>;
  readonly bytes: number;
  readonly limits: StoreLimits;
}

export interface Store {
  /** The only write path. Redacts, timestamps and evicts to stay inside the budget. */
  record(event: {
    name: string;
    correlationId: string;
    fields?: Readonly<Record<string, unknown>>;
    at?: number;
  }): TraceEvent;
  counter(name: string, by?: number): void;
  gap(reason: string, by?: number): void;
  snapshot(): Snapshot;
}

export function createStore(limits: StoreLimits, now: () => number): Store {
  if (!(limits.maxEvents > 0) || !(limits.maxBytes > 0)) {
    throw new TypeError(
      "store limits must be positive; an unbounded store is a leak",
    );
  }
  const events: TraceEvent[] = [];
  const counters: Record<string, number> = Object.create(null);
  const gaps: Record<string, number> = Object.create(null);
  let bytes = 0;

  const sizeOf = (event: TraceEvent): number =>
    new TextEncoder().encode(JSON.stringify(event)).length;

  const bump = (bag: Record<string, number>, key: string, by: number): void => {
    bag[key] = (bag[key] ?? 0) + by;
  };

  return {
    record(event) {
      if (typeof event.name !== "string" || event.name === "") {
        throw new TypeError(
          "an event needs a name; an unnamed event is not a trace",
        );
      }
      const stored: TraceEvent = {
        at: event.at ?? now(),
        name: event.name,
        correlationId: event.correlationId,
        // `redact` returns a new value; the caller keeps nothing that points at the original.
        fields: redact(event.fields ?? {}) as Readonly<Record<string, unknown>>,
      };
      events.push(stored);
      bytes += sizeOf(stored);
      // Evict oldest-first. The loop is bounded by the array length, so a single oversized event cannot
      // spin here: it is evicted itself, and counted, and the store still reports honestly.
      let evicted = 0;
      while (
        (events.length > limits.maxEvents || bytes > limits.maxBytes) &&
        events.length > 0
      ) {
        const gone = events.shift();
        bytes -= gone ? sizeOf(gone) : 0;
        evicted += 1;
      }
      if (evicted > 0) bump(gaps, "store:evicted-oldest", evicted);
      if (bytes < 0) bytes = 0;
      return stored;
    },
    counter(name, by = 1) {
      bump(counters, name, by);
    },
    gap(reason, by = 1) {
      bump(gaps, reason, by);
    },
    snapshot() {
      return {
        events: [...events],
        counters: { ...counters },
        gaps: { ...gaps },
        bytes,
        limits: { ...limits },
      };
    },
  };
}

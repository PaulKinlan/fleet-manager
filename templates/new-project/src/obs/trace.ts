// src/obs/trace.ts — the tracing API an app calls, and the shape of a traced unit of work.
//
// "Comprehensive logic tracing so we can inspect the system as it runs" (Paul, 2026-10-13, `fleet-sjaf`).
// A trace is not a log line: it has a correlation id that the request, the job the request started, and the
// report the browser posted afterwards all carry (`./ids.ts`), and every event keeps the same id so the
// whole path can be reconstructed from the bounded store.
//
// Three deliberate limits:
//  * `span` is SYNCHRONOUS. An async span needs cancellation, orphan detection and a completion guarantee,
//    and a template that gets that wrong leaks timers; the app can wrap `spanAsync` around this when it
//    needs one, with its own teardown.
//  * Durations come from the injected clock, never `Date.now()` here - a suite asserting on wall-clock time
//    turns red under load (docs/speed.md P3, fleet-32au/txtu).
//  * Fields are redacted by the store, not by this file, so there is exactly one redaction point.

import { type IdScope, newCorrelationId } from "./ids.ts";
import type { Store } from "./store.ts";

export interface Trace {
  readonly correlationId: string;
  readonly scope: IdScope;
  /** Record a structured event. `fields` is redacted and bounded on the way into the store. */
  event(name: string, fields?: Readonly<Record<string, unknown>>): void;
  /** Time a synchronous unit of work and record it, even when it throws. The event's `outcome` says which. */
  span<T>(
    name: string,
    fields: Readonly<Record<string, unknown>>,
    fn: () => T,
  ): T;
  /** Close the trace. Idempotent: a double `end` records nothing the second time. */
  end(fields?: Readonly<Record<string, unknown>>): void;
}

export function startTrace(
  store: Store,
  scope: IdScope,
  correlationId?: string | null,
  now: () => number = () => Date.now(),
): Trace {
  const id = correlationId && correlationId.length > 0
    ? correlationId
    : newCorrelationId(scope);
  let ended = false;
  const emit = (
    name: string,
    fields: Readonly<Record<string, unknown>>,
  ): void => {
    store.record({ name, correlationId: id, fields, at: now() });
  };
  emit(`${scope}.start`, {});
  return {
    correlationId: id,
    scope,
    event(name, fields = {}) {
      emit(name, fields);
    },
    span(name, fields, fn) {
      const started = now();
      try {
        const value = fn();
        emit(name, { ...fields, outcome: "ok", durationMs: now() - started });
        return value;
      } catch (error) {
        emit(name, {
          ...fields,
          outcome: "error",
          error: error instanceof Error
            ? `${error.name}: ${error.message}`
            : String(error),
          durationMs: now() - started,
        });
        throw error;
      }
    },
    end(fields = {}) {
      if (ended) return;
      ended = true;
      emit(`${scope}.end`, fields);
    },
  };
}

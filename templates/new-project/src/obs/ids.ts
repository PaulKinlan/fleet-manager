// src/obs/ids.ts — correlation ids, and the rule that a client-supplied one is never trusted.
//
// "Comprehensive logic tracing so we can inspect the system as it runs" (Paul, 2026-10-13, `fleet-sjaf`)
// only works if one id follows a piece of work through every hop: the HTTP request, the job/agent it
// started, and the report the browser posts afterwards. So an id carries its SCOPE (`req`, `job`, `rep`)
// and the scope is part of the format - a grep for `req-` is a list of requests, and an id that claims to
// be a request cannot be produced while starting a job.
//
// PURE: no clock, no randomness at import time, no ambient state. `crypto.randomUUID()` is the only
// capability used, which is why a suite can call this in a loop without touching the machine.

const PREFIX: Readonly<Record<string, string>> = {
  request: "req",
  job: "job",
  report: "rep",
};

export type IdScope = keyof typeof PREFIX;

/** `<scope>-<128 bits of hex>`. Hex rather than base32 so the id survives a URL, a log line, a header and
 * a shell argument unchanged. */
const ID_RE = /^(?:req|job|rep)-[0-9a-f]{32}$/;

/** A W3C trace context, for the case where the app already speaks it (`traceparent`). We accept one
 * inbound and mint our own id, rather than adopting a foreign format as our primary key. */
const TRACEPARENT_RE = /^00-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}$/;

export function newCorrelationId(scope: IdScope): string {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  let hex = "";
  for (const b of bytes) hex += b.toString(16).padStart(2, "0");
  return `${PREFIX[scope]}-${hex}`;
}

export function isCorrelationId(value: unknown): value is string {
  return typeof value === "string" && ID_RE.test(value);
}

export function scopeOf(id: string): IdScope | undefined {
  for (const [scope, prefix] of Object.entries(PREFIX)) {
    if (id.startsWith(`${prefix}-`)) return scope as IdScope;
  }
  return undefined;
}

/**
 * The ONLY way an inbound value becomes a correlation id. Anything that is not exactly our format is
 * discarded and replaced, and the reason is recorded - an id is written into logs, into the admin view and
 * into `x-correlation-id` on the way out, so accepting a caller's string unvalidated is a log-injection and
 * a header-injection surface (`roles/lessons.md`: verify the shape, do not trust the field).
 */
export function adoptCorrelationId(
  inbound: string | null | undefined,
  scope: IdScope,
): { id: string; adopted: boolean; rejected?: string } {
  if (inbound == null || inbound === "") {
    return { id: newCorrelationId(scope), adopted: false };
  }
  if (isCorrelationId(inbound)) {
    // A caller may only continue a chain in the same scope it claims to be.
    return scopeOf(inbound) === scope ? { id: inbound, adopted: true } : {
      id: newCorrelationId(scope),
      adopted: false,
      rejected: "scope-mismatch",
    };
  }
  if (TRACEPARENT_RE.test(inbound)) {
    return {
      id: newCorrelationId(scope),
      adopted: false,
      rejected: "traceparent-not-adopted",
    };
  }
  return { id: newCorrelationId(scope), adopted: false, rejected: "malformed" };
}

/** `traceparent` for an outbound call, derived from the id's low 128 bits. Present so an app can join this
 * trace to a distributed one without us adopting W3C ids as the primary key. */
export function traceParent(correlationId: string, sampled = true): string {
  if (!isCorrelationId(correlationId)) {
    throw new TypeError(
      `not a correlation id: ${JSON.stringify(correlationId)}`,
    );
  }
  const traceId = correlationId.slice(4).padEnd(32, "0").slice(0, 32);
  return `00-${traceId}-${crypto.randomUUID().replace(/-/g, "").slice(0, 16)}-${
    sampled ? "01" : "00"
  }`;
}

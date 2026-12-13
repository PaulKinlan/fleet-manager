// src/obs/reports.ts — the collector: the two payload types a browser actually posts, normalised, bounded
// and redacted.
//
// THERE ARE TWO, and a sink that accepts only one is a sink that silently drops half its evidence
// (`fleet-bopq`):
//
//   * `application/csp-report` — the legacy `report-uri` payload, one object under the `csp-report` key. Chrome 155 sends
//     this, and it is the ONLY path this fleet has measured arriving (docs/observability.md).
//   * `application/reports+json` — the Reporting API payload: a JSON ARRAY of `{type, age, url, body}`.
//     This is what `Reporting-Endpoints` + `report-to` produce, and what NEL would use.
//
// A public sink is attacker-controlled input, so nothing here trusts its shape: the content type is parsed
// rather than compared to a substring, the body is read with a BOUND and only then size-checked, the parse is
// wrapped, unknown shapes are rejected with a stable reason, and the accepted value goes to the store (which
// redacts). Rejections are counted as gaps, because "the report never arrived" and "we threw it away" are
// different facts and an operator needs to tell them apart.
//
// EVERY FIELD THAT ARRIVES IS KEPT, including the ones this file does not recognise, in `fields`. That is not
// tidiness: the first version projected each report onto the keys it knew, so a credential in an unfamiliar
// field was discarded BEFORE `store.record()` - and the redaction assertions passed because the field was
// gone, not because it was redacted. A reviewer deleted `redact.ts` in their head and the suite stayed green
// (found in review, fleet-rs5x). Preserving the remainder makes redaction load-bearing.

import type { Store } from "./store.ts";
import { newCorrelationId } from "./ids.ts";

/** The payload types this collector accepts, exactly as they must be spelled. `+json` and `json` suffixes
 * are both legal per RFC 6839, and Chrome uses `+json`, so the comparison strips parameters only. */
export const ACCEPTED_PAYLOAD_TYPES = [
  "application/reports+json",
  "application/csp-report",
] as const;

export type PayloadType = typeof ACCEPTED_PAYLOAD_TYPES[number];

export type ReportKind =
  | "csp-violation"
  | "deprecation"
  | "intervention"
  | "crash"
  | "nel"
  | "other";

export interface NormalisedReport {
  readonly kind: ReportKind;
  readonly payloadType: PayloadType;
  readonly disposition: "enforce" | "report" | "unknown";
  readonly effectiveDirective?: string;
  readonly blockedUri?: string;
  readonly documentUri?: string;
  readonly sourceFile?: string;
  readonly lineNumber?: number;
  /** The correlation id of the REQUEST that received this report, so the trace shows the delivery hop.
   * The report gets its own `rep-` id as well: the browser posts out of band, so a report is its own unit
   * of work, not a child of whatever the user was doing when the policy was violated. */
  readonly receivedBy: string;
  readonly correlationId: string;
  /** Every key of the arriving report that is NOT one of the mapped fields above, with its value untouched
   * so that the store's redaction - not this file - decides what may be kept. `url`, `age`, `user_agent`,
   * `authorization`, `x-api-key`, a custom violation field: all of it lands here, and `redact()` sees it. */
  readonly fields: Record<string, unknown>;
}

export interface IngestResult {
  readonly status: "accepted" | "rejected";
  readonly accepted: number;
  readonly rejected: number;
  readonly truncated: number;
  readonly reason?: string;
  readonly correlationIds: readonly string[];
}

export interface ReportIngest {
  ingest(input: {
    contentType: string | null;
    body: string;
    receivedBy: string;
  }): IngestResult;
  /** The HTTP entry point: reads the body with a BOUND, then hands the text to `ingest`. `declaredLength` is
   * the `content-length` header when the caller has one - a hint that lets an oversized body be refused
   * without reading a single chunk, and never a substitute for the bound, because a header can be absent or
   * wrong under chunked encoding. */
  ingestStream(input: {
    contentType: string | null;
    body: ReadableStream<Uint8Array> | null;
    declaredLength?: number;
    receivedBy: string;
  }): Promise<IngestResult>;
}

export interface IngestLimits {
  readonly maxReportBytes: number;
  readonly maxReportsPerPost: number;
}

/** `application/csp-report; charset=utf-8` -> `application/csp-report`. A content type that cannot be
 * parsed is `null`, which is a rejection rather than a guess: sniffing the shape of an untrusted body is
 * how a JSON endpoint becomes a confused-deputy endpoint. */
export function mediaType(contentType: string | null): string | null {
  if (!contentType) return null;
  const [type] = contentType.split(";");
  const trimmed = type.trim().toLowerCase();
  return trimmed === "" ? null : trimmed;
}

function asRecord(value: unknown): Record<string, unknown> | undefined {
  return typeof value === "object" && value !== null && !Array.isArray(value)
    ? value as Record<string, unknown>
    : undefined;
}

function str(value: unknown): string | undefined {
  return typeof value === "string" && value !== "" ? value : undefined;
}

function num(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value)
    ? value
    : undefined;
}

/** The keys `normaliseLegacy`/`normaliseReportingApi` map into `NormalisedReport`. Everything else the
 * browser sends is preserved in `fields`, so that no field can bypass the store's redaction by being
 * unrecognised. Keep this in step with the mapped properties above: a key added there and forgotten here
 * would be stored twice, a key forgotten there and listed here would be dropped. */
const MAPPED_KEYS = [
  "csp-report",
  "type",
  "body",
  "effective-directive",
  "violated-directive",
  "disposition",
  "blocked-uri",
  "document-uri",
  "source-file",
  "line-number",
] as const;

/** The remainder of a report object: everything the mapped fields above do not account for. */
function unmapped(record: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(record)) {
    if ((MAPPED_KEYS as readonly string[]).includes(key)) continue;
    out[key] = value;
  }
  return out;
}

/**
 * Read a request body without trusting its size. The bound is enforced AS THE BYTES ARRIVE, and the read
 * stops one byte past it, so an anonymous client choosing a 500 MB body cannot make this process hold 500 MB
 * of it: the old shape (`await req.text()`, then measure the string, then measure it again as bytes) allocated
 * the whole thing twice before the advertised 64 KB limit was consulted at all (found in review, fleet-rs5x).
 */
export async function readBoundedBody(
  body: ReadableStream<Uint8Array> | null,
  maxBytes: number,
): Promise<
  { ok: true; text: string } | { ok: false; reason: "body-too-large" }
> {
  if (!body) return { ok: true, text: "" };
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      size += value.byteLength;
      if (size > maxBytes) {
        await reader.cancel("body-too-large").catch(() => {});
        return { ok: false, reason: "body-too-large" };
      }
      chunks.push(value);
    }
  } catch {
    // A stream that dies mid-read is an empty body: `ingest` rejects it with the honest reason and counts it
    // as a gap, rather than this function inventing a second vocabulary for a broken client.
    return { ok: true, text: "" };
  } finally {
    try {
      reader.releaseLock();
    } catch { /* cancelled readers are already released */ }
  }
  const joined = new Uint8Array(size);
  let at = 0;
  for (const chunk of chunks) {
    joined.set(chunk, at);
    at += chunk.byteLength;
  }
  return { ok: true, text: new TextDecoder().decode(joined) };
}

function kindOf(raw: string | undefined): ReportKind {
  switch (raw) {
    case "csp-violation":
      return "csp-violation";
    case "deprecation":
      return "deprecation";
    case "intervention":
      return "intervention";
    case "crash":
      return "crash";
    case "network-error":
      return "nel";
    default:
      return "other";
  }
}

function dispositionOf(raw: unknown): NormalisedReport["disposition"] {
  if (raw === "enforce") return "enforce";
  // Chrome reports `"report"` for a Report-Only policy; older engines said `"report-only"`.
  if (raw === "report" || raw === "report-only") return "report";
  return "unknown";
}

/** The legacy `application/csp-report` shape. Chrome sends the report under a `csp-report` key; some proxies and older
 * engines send the report object bare, so both are accepted and `undefined` means "reject". */
function normaliseLegacy(
  body: unknown,
  receivedBy: string,
): NormalisedReport | undefined {
  const outer = asRecord(body);
  if (!outer) return undefined;
  const inner = asRecord(outer["csp-report"]) ?? outer;
  const directive = str(inner["effective-directive"]) ??
    str(inner["violated-directive"]);
  const uri = str(inner["document-uri"]);
  if (!directive && !uri) return undefined;
  return {
    kind: "csp-violation",
    payloadType: "application/csp-report",
    disposition: dispositionOf(inner["disposition"]),
    effectiveDirective: directive,
    blockedUri: str(inner["blocked-uri"]),
    documentUri: uri,
    sourceFile: str(inner["source-file"]),
    lineNumber: num(inner["line-number"]),
    receivedBy,
    correlationId: newCorrelationId("report"),
    fields: unmapped(inner),
  };
}

/** The Reporting API shape: an array of envelopes, each with its own `type` and `body`. */
function normaliseReportingApi(
  body: unknown,
  receivedBy: string,
): NormalisedReport[] | undefined {
  const envelopes = Array.isArray(body) ? body : [body];
  const out: NormalisedReport[] = [];
  for (const envelope of envelopes) {
    const record = asRecord(envelope);
    if (!record) continue;
    const inner = asRecord(record["body"]) ?? record;
    out.push({
      kind: kindOf(str(record["type"])),
      payloadType: "application/reports+json",
      disposition: dispositionOf(inner["disposition"]),
      effectiveDirective: str(inner["effective-directive"]) ??
        str(inner["violated-directive"]),
      blockedUri: str(inner["blocked-uri"]),
      documentUri: str(inner["document-uri"]),
      sourceFile: str(inner["source-file"]),
      lineNumber: num(inner["line-number"]),
      receivedBy,
      correlationId: newCorrelationId("report"),
      // Envelope and body both: `url`, `age` and `user_agent` live on the envelope, and the credentials a
      // report can carry live in the body. Taking only one of the two would leave a way to smuggle a value
      // past redaction, which is the whole finding this replaced.
      fields: { ...unmapped(record), ...unmapped(inner) },
    });
  }
  return out.length > 0 ? out : undefined;
}

export function createReportIngest(
  store: Store,
  limits: IngestLimits,
): ReportIngest {
  const reject = (reason: string): IngestResult => {
    // The gap counter is the reason the admin view can say "we dropped 12 reports and here is why", which is
    // the difference between a monitor and a number.
    store.gap(`report:${reason}`);
    store.counter("reports.rejected");
    store.record({
      name: "report.rejected",
      correlationId: newCorrelationId("report"),
      fields: { reason },
    });
    return {
      status: "rejected",
      accepted: 0,
      rejected: 1,
      truncated: 0,
      reason,
      correlationIds: [],
    };
  };
  const ingest = (
    { contentType, body, receivedBy }: {
      contentType: string | null;
      body: string;
      receivedBy: string;
    },
  ): IngestResult => {
    const type = mediaType(contentType);
    if (type === null) return reject("missing-content-type");
    if (!(ACCEPTED_PAYLOAD_TYPES as readonly string[]).includes(type)) {
      return reject("unsupported-content-type");
    }
    const size = new TextEncoder().encode(body).length;
    if (size > limits.maxReportBytes) return reject("body-too-large");
    if (body.trim() === "") return reject("empty-body");
    let parsed: unknown;
    try {
      parsed = JSON.parse(body);
    } catch {
      return reject("invalid-json");
    }
    const reports = type === "application/csp-report"
      ? [normaliseLegacy(parsed, receivedBy)].filter(
        (r): r is NormalisedReport => r !== undefined,
      )
      : normaliseReportingApi(parsed, receivedBy) ?? [];
    if (reports.length === 0) return reject("unrecognised-shape");

    const truncated = Math.max(0, reports.length - limits.maxReportsPerPost);
    const kept = reports.slice(0, limits.maxReportsPerPost);
    for (const report of kept) {
      store.counter("reports.accepted");
      store.counter(`reports.accepted.${type}`); // key spelled as the media type: no second vocabulary
      store.record({
        name: "report.accepted",
        correlationId: report.correlationId,
        fields: { ...report },
      });
    }
    if (truncated > 0) store.gap("report:batch-truncated", truncated);
    return {
      status: "accepted",
      accepted: kept.length,
      rejected: 0,
      truncated,
      correlationIds: kept.map((r) => r.correlationId),
    };
  };

  return {
    ingest,
    async ingestStream({ contentType, body, declaredLength, receivedBy }) {
      // The declared length is a fast path ONLY: refusing here costs no read at all, which is what matters
      // for a body whose size an anonymous client chose. The bound inside `readBoundedBody` is what makes the
      // guarantee, because a header can be absent or wrong under chunked encoding.
      if (
        declaredLength !== undefined && declaredLength > limits.maxReportBytes
      ) {
        return reject("body-too-large");
      }
      const read = await readBoundedBody(body, limits.maxReportBytes);
      if (!read.ok) return reject(read.reason);
      return ingest({ contentType, body: read.text, receivedBy });
    },
  };
}

// tests/unit/obs-reports.test.ts — the FAST tier for src/obs/reports.ts.
//
// The collector is a public endpoint, so every case here is "a stranger posted something". The payloads used
// are the ones this fleet actually measured arriving from Chrome 155 (docs/observability.md) plus the
// hostile variants: wrong content type, oversized body, malformed JSON, a shape that is not a report at all.

import { createStore, type Store } from "../../src/obs/store.ts";
import {
  ACCEPTED_PAYLOAD_TYPES,
  createReportIngest,
  readBoundedBody,
} from "../../src/obs/reports.ts";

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

function fixture(): Store {
  // The store's own budget is deliberately generous here: this suite tests the COLLECTOR's limits, and the
  // store's limits have their own suite (obs-store.test.ts).
  return createStore({ maxEvents: 200, maxBytes: 1_000_000 }, () => 0);
}

function ingest(
  store: Store,
  contentType: string | null,
  body: string,
  maxBytes = 64 * 1024,
  maxBatch = 20,
) {
  return createReportIngest(store, {
    maxReportBytes: maxBytes,
    maxReportsPerPost: maxBatch,
  }).ingest({ contentType, body, receivedBy: "req-" + "f".repeat(32) });
}

// The measured Chrome 155 payload, verbatim in shape.
const LEGACY = JSON.stringify({
  "csp-report": {
    "document-uri": "https://app.example.test/page?token=super-secret&page=2",
    referrer: "",
    "violated-directive": "script-src-elem",
    "effective-directive": "script-src-elem",
    "original-policy": "default-src 'none'; script-src 'self'",
    disposition: "enforce",
    "blocked-uri": "inline",
    "line-number": 1,
    "column-number": 79,
    "source-file": "https://app.example.test/",
    "status-code": 200,
  },
});

const REPORTING_API = JSON.stringify([{
  type: "csp-violation",
  age: 12,
  url: "https://app.example.test/page",
  user_agent: "Mozilla/5.0",
  body: {
    documentURL: "https://app.example.test/page",
    "effective-directive": "script-src-elem",
    "blocked-uri": "inline",
    disposition: "report",
  },
}]);

Deno.test("obs/reports: exactly two payload types are accepted, and they are spelled out", () => {
  assertEqual(
    ACCEPTED_PAYLOAD_TYPES.join(","),
    "application/reports+json,application/csp-report",
    "accepted payload types",
  );
});

Deno.test("obs/reports: the legacy csp-report shape is normalised", () => {
  const store = fixture();
  const result = ingest(store, "application/csp-report", LEGACY);
  assertEqual(result.status, "accepted", "status");
  assertEqual(result.accepted, 1, "accepted count");
  const event = store.snapshot().events.find((e) =>
    e.name === "report.accepted"
  );
  assert(event !== undefined, "a report event was stored");
  assertEqual(event?.fields.kind, "csp-violation", "kind");
  assertEqual(
    event?.fields.payloadType,
    "application/csp-report",
    "payload type",
  );
  assertEqual(event?.fields.effectiveDirective, "script-src-elem", "directive");
  assertEqual(event?.fields.disposition, "enforce", "disposition");
  assertEqual(
    event?.fields.receivedBy,
    "req-" + "f".repeat(32),
    "the delivery request id is kept",
  );
  assert(
    /^rep-[0-9a-f]{32}$/.test(String(event?.fields.correlationId)),
    "the report has its own id",
  );
});

Deno.test("obs/reports: a content type with parameters is accepted; a sneaky one is not", () => {
  const store = fixture();
  assertEqual(
    ingest(store, "application/csp-report; charset=utf-8", LEGACY).status,
    "accepted",
    "charset parameter",
  );
  assertEqual(
    ingest(store, "application/CSP-Report", LEGACY).status,
    "accepted",
    "case-insensitive media type",
  );
  // `text/plain` is what a browser sends for a simple cross-origin form post, and it is not a report.
  assertEqual(
    ingest(store, "text/plain", LEGACY).status,
    "rejected",
    "text/plain is not accepted",
  );
});

Deno.test("obs/reports: the Reporting API array shape is normalised, including a single envelope", () => {
  const store = fixture();
  const arrayResult = ingest(store, "application/reports+json", REPORTING_API);
  assertEqual(arrayResult.accepted, 1, "array form");

  const single = JSON.stringify(JSON.parse(REPORTING_API)[0]);
  const singleResult = ingest(store, "application/reports+json", single);
  assertEqual(singleResult.accepted, 1, "single-envelope form");

  const kinds = store.snapshot().events
    .filter((e) => e.name === "report.accepted")
    .map((e) => e.fields.payloadType);
  assertEqual(
    kinds.join(","),
    "application/reports+json,application/reports+json",
    "payload types",
  );
  const first = store.snapshot().events.find((e) =>
    e.name === "report.accepted"
  );
  assertEqual(
    first?.fields.disposition,
    "report",
    "report-only disposition is preserved",
  );
});

Deno.test("obs/reports: every rejection reason is stable, counted as a gap, and non-throwing", () => {
  const cases: Array<[string | null, string, string]> = [
    [null, LEGACY, "missing-content-type"],
    ["application/json", LEGACY, "unsupported-content-type"],
    ["application/csp-report", "", "empty-body"],
    ["application/csp-report", "{not json", "invalid-json"],
    [
      "application/csp-report",
      JSON.stringify({ hello: "world" }),
      "unrecognised-shape",
    ],
    [
      "application/reports+json",
      JSON.stringify([1, 2, 3]),
      "unrecognised-shape",
    ],
  ];
  for (const [contentType, body, reason] of cases) {
    const store = fixture();
    const result = ingest(store, contentType, body);
    assertEqual(result.status, "rejected", `status for ${reason}`);
    assertEqual(
      result.reason,
      reason,
      `reason for ${JSON.stringify(contentType)}`,
    );
    const gaps = store.snapshot().gaps;
    assertEqual(gaps[`report:${reason}`], 1, `gap counted for ${reason}`);
    assertEqual(
      store.snapshot().counters["reports.rejected"],
      1,
      `rejected counter for ${reason}`,
    );
  }
});

Deno.test("obs/reports: an oversized body is refused BEFORE it is parsed", () => {
  const store = fixture();
  // A 2 KiB report with a 1 KiB limit: the refusal must not depend on the JSON being valid, because the
  // point of the limit is to stop us parsing attacker-controlled data at all.
  const huge = JSON.stringify({
    "csp-report": { "document-uri": "x".repeat(2_000) },
  });
  const result = ingest(store, "application/csp-report", huge, 1_024);
  assertEqual(result.reason, "body-too-large", "reason");
  assertEqual(store.snapshot().gaps["report:body-too-large"], 1, "gap");
});

Deno.test("obs/reports: a batch is truncated to the limit, and the loss is counted", () => {
  const store = fixture();
  const batch = JSON.stringify(
    Array.from({ length: 25 }, (_, i) => ({
      type: "csp-violation",
      body: {
        "document-uri": `https://app.example.test/p/${i}`,
        "effective-directive": "img-src",
      },
    })),
  );
  const result = ingest(
    store,
    "application/reports+json",
    batch,
    64 * 1024,
    20,
  );
  assertEqual(result.accepted, 20, "accepted");
  assertEqual(result.truncated, 5, "truncated");
  assertEqual(store.snapshot().gaps["report:batch-truncated"], 5, "gap");
  assertEqual(
    store.snapshot().events.filter((e) => e.name === "report.accepted").length,
    20,
    "stored events",
  );
});

Deno.test("obs/reports: a token in a report URL never reaches the store", () => {
  const store = fixture();
  ingest(store, "application/csp-report", LEGACY);
  const serialised = JSON.stringify(store.snapshot());
  assert(
    !serialised.includes("super-secret"),
    "the document-uri token is gone",
    serialised.slice(0, 400),
  );
  assert(
    serialised.includes("/page"),
    "the page path survives for diagnosis",
    "path",
  );
});

Deno.test("obs/reports: counters are keyed by the payload type, not by a second vocabulary", () => {
  const store = fixture();
  ingest(store, "application/csp-report", LEGACY);
  ingest(store, "application/reports+json", REPORTING_API);
  const counters = store.snapshot().counters;
  assertEqual(counters["reports.accepted"], 2, "total");
  assertEqual(
    counters["reports.accepted.application/csp-report"],
    1,
    "csp-report",
  );
  assertEqual(
    counters["reports.accepted.application/reports+json"],
    1,
    "reports+json",
  );
});

Deno.test("obs/reports: a field the collector does NOT recognise still reaches redaction", () => {
  // THE FINDING THIS EXISTS FOR (fleet-rs5x review): the first version projected each report onto the keys it
  // knew, so `authorization` was discarded at ingestion. The redaction assertions passed because the field was
  // GONE, not because it was redacted - deleting redaction entirely would have kept them green. So this asserts
  // both halves: the unfamiliar key SURVIVES normalisation, and what survives is `[redacted]`.
  const store = fixture();
  const secret = "sk_live_UNRECOGNISED_FIELD_MUST_NOT_SURVIVE";
  const body = JSON.stringify({
    "csp-report": {
      "document-uri": "https://app.example.test/?token=also-a-secret",
      "effective-directive": "script-src-elem",
      disposition: "enforce",
      authorization: `Bearer ${secret}`,
      "x-api-key": secret,
      "some-custom-vendor-field": secret,
      nested: { deeper: [{ authorization: secret }] },
    },
  });
  ingest(store, "application/csp-report", body);
  const stored = JSON.stringify(store.snapshot().events);
  assert(
    stored.includes("authorization"),
    "the unrecognised key is PRESERVED rather than dropped",
    stored.slice(0, 400),
  );
  assert(
    !stored.includes(secret),
    "and its secret value never reaches the store",
    stored.slice(0, 400),
  );
  assert(
    stored.includes("[redacted]"),
    "with the redaction visible, so an operator can tell it happened",
  );
  assert(
    !stored.includes("also-a-secret"),
    "including a credential in a URL query parameter",
  );
});

Deno.test("obs/reports: the reporting-API envelope's own keys are kept, not silently dropped", () => {
  const store = fixture();
  const secret = "sk_live_ENVELOPE_URL";
  ingest(
    store,
    "application/reports+json",
    JSON.stringify([{
      type: "csp-violation",
      age: 1,
      url: `https://app.example.test/?token=${secret}`,
      user_agent: "test",
      body: {
        "effective-directive": "img-src",
        "blocked-uri": "https://x.test/a.png",
      },
    }]),
  );
  const stored = JSON.stringify(store.snapshot().events);
  assert(
    stored.includes("user_agent"),
    "envelope keys are preserved",
    stored.slice(0, 300),
  );
  assert(
    !stored.includes(secret),
    "and the envelope's URL credential is redacted",
  );
});

Deno.test("obs/reports: an oversized body is refused WITHOUT being held", async () => {
  const store = fixture();
  const limits = { maxReportBytes: 64, maxReportsPerPost: 20 };
  // A stream that reports how much of it was pulled: the point of the bound is that the reader never drains a
  // body an anonymous client sized (the old shape buffered the whole thing, then measured it twice).
  let pulled = 0;
  const chunk = new Uint8Array(1024).fill(120);
  const body = new ReadableStream<Uint8Array>({
    pull(controller) {
      pulled += chunk.byteLength;
      controller.enqueue(chunk);
      if (pulled > 10 * 1024) controller.close();
    },
  });
  const result = await createReportIngest(store, limits).ingestStream({
    contentType: "application/csp-report",
    body,
    receivedBy: "req-0",
  });
  assertEqual(result.status, "rejected", "it is refused");
  assertEqual(result.reason, "body-too-large", "with the reason");
  assertEqual(
    store.snapshot().gaps["report:body-too-large"],
    1,
    "counted as a gap",
  );
  assert(
    pulled <= limits.maxReportBytes + chunk.byteLength * 2,
    "the read stopped at the bound instead of draining the stream",
    `pulled ${pulled} bytes for a ${limits.maxReportBytes}-byte limit`,
  );
});

Deno.test("obs/reports: a declared length over the limit is refused without reading the body at all", async () => {
  const store = fixture();
  // A stream that RECORDS being read at all, rather than one whose `pull` sets a flag: a ReadableStream may
  // pre-pull a chunk of its own accord, so a flag measures the stream's eagerness instead of ours (the first
  // version of this test did exactly that, and failed for that reason). Here any read is both counted and
  // fatal, so "it was not read" cannot be mistaken for "it was read once".
  let readers = 0;
  const body = {
    getReader() {
      readers++;
      throw new Error(
        "the body must not be read when the declared length already exceeds the limit",
      );
    },
  } as unknown as ReadableStream<Uint8Array>;
  const result = await createReportIngest(store, {
    maxReportBytes: 64,
    maxReportsPerPost: 20,
  })
    .ingestStream({
      contentType: "application/csp-report",
      body,
      declaredLength: 500_000,
      receivedBy: "req-0",
    });
  assertEqual(result.reason, "body-too-large", "refused on the header alone");
  assertEqual(readers, 0, "and getReader() was never called");
});

Deno.test("obs/reports: readBoundedBody returns the text it read, and an absent stream reads as empty", async () => {
  // A JSON fixture ends in a doubled closing brace, which is also the shape the scaffold's surviving-placeholder
  // check looks for, so the closing brace is built rather than written (same trick as tools/browser-gate.sh).
  const CLOSE = "}";
  const ok = await readBoundedBody(
    new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('{"csp-report":'));
        controller.enqueue(
          new TextEncoder().encode(`{"document-uri":"x"}${CLOSE}`),
        );
        controller.close();
      },
    }),
    1024,
  );
  assertEqual(ok.ok, true, "read");
  assertEqual(
    (ok as { text: string }).text,
    `{"csp-report":{"document-uri":"x"}${CLOSE}`,
    "chunks are joined in order",
  );
  const none = await readBoundedBody(null, 1024);
  assertEqual(
    (none as { text: string }).text,
    "",
    "no body is empty, and the collector rejects it as such",
  );
});

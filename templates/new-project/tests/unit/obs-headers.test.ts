// tests/unit/obs-headers.test.ts — the FAST tier for src/obs/headers.ts.
//
// Every assertion here is a decision from `fleet-bopq` made mechanical, and two of them are decisions the
// obvious implementation gets wrong: exactly ONE CSP header is emitted (never enforce and report-only
// together), and a reporting directive is never emitted without a sink.

import { ObservabilityError, resolveConfig } from "../../src/obs/config.ts";
import {
  buildSecurityHeaders,
  cspHeaderName,
  deliveryInForce,
  sinkRoute,
} from "../../src/obs/headers.ts";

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

const SINK = "https://app.example.test/__reports";

function headers(
  overrides: Record<string, unknown> = {},
): Record<string, string> {
  return buildSecurityHeaders(
    resolveConfig({ kind: "web-service", ...overrides }),
  );
}

Deno.test("obs/headers: the enforced policy is app-specific, not a wildcard, and carries report-uri", () => {
  const h = headers({ reportSink: { url: SINK } });
  const policy = h["content-security-policy"];
  assert(policy !== undefined, "the enforced header is emitted");
  assertEqual(
    h["content-security-policy-report-only"],
    undefined,
    "and only that one",
  );
  assert(policy.includes("default-src 'none'"), policy);
  assert(policy.includes("base-uri 'none'"), "base-uri is locked");
  assert(policy.includes("frame-ancestors 'none'"), "framing is refused");
  assert(policy.includes(`report-uri ${SINK}`), policy);
  assert(
    !policy.includes("report-to"),
    "report-to is NOT added alongside report-uri (measured)",
  );
  assertEqual(
    h["reporting-endpoints"],
    `obs="${SINK}"`,
    "the Reporting-Endpoints declaration",
  );
  assertEqual(h["nel"], undefined, "NEL is off unless asked for");
  assertEqual(
    h["report-to"],
    undefined,
    "in report-uri-only mode the deprecated standalone header is absent: no CSP directive references a " +
      "group, so declaring one would name something nothing uses",
  );
});

Deno.test("obs/headers: enforce and report-only are mutually exclusive, never both", () => {
  for (const mode of ["enforce", "report-only"] as const) {
    const h = headers({ reportSink: { url: SINK }, mode });
    const enforcing = h["content-security-policy"];
    const observing = h["content-security-policy-report-only"];
    assertEqual(
      enforcing === undefined || observing === undefined,
      true,
      `mode ${mode} emits exactly one CSP header`,
    );
    assertEqual(
      cspHeaderName(mode),
      mode === "report-only"
        ? "content-security-policy-report-only"
        : "content-security-policy",
      `header name for ${mode}`,
    );
    assert(
      (mode === "report-only" ? observing : enforcing)?.includes(
        "report-uri",
      ) ?? false,
      `mode ${mode} wires the sink`,
    );
  }
});

Deno.test("obs/headers: delivery modes change WHICH directives are emitted, and both is documented", () => {
  const reportUri = headers({
    reportSink: { url: SINK },
    delivery: "report-uri",
  });
  assert(
    reportUri["content-security-policy"].includes(`report-uri ${SINK}`),
    "report-uri",
  );
  assert(
    !reportUri["content-security-policy"].includes("report-to"),
    "no report-to",
  );

  const api = headers({ reportSink: { url: SINK }, delivery: "reporting-api" });
  assertEqual(
    api["content-security-policy"].includes(`report-to obs`),
    true,
    `report-to present: ${api["content-security-policy"]}`,
  );
  assertEqual(
    api["content-security-policy"].includes("report-uri"),
    false,
    "no legacy directive",
  );
  assertEqual(
    api["reporting-endpoints"],
    `obs="${SINK}"`,
    "the name the directive references",
  );
  // The whole standard set, not the two anyone remembers: the CSP carries `report-to`, and the deprecated
  // standalone header is the declaration an engine that predates Reporting-Endpoints resolves that group
  // through. Both name the SAME url, so there is one reporting URL and two spellings of it.
  const reportTo = JSON.parse(api["report-to"] ?? "{}") as {
    group?: string;
    max_age?: number;
    endpoints?: { url: string }[];
  };
  assertEqual(
    reportTo.group,
    "obs",
    "Report-To names the same group as the directive",
  );
  assertEqual(reportTo.endpoints?.[0]?.url, SINK, "and the same sink URL");
  assert(reportTo.max_age !== undefined, "with the lifetime the spec requires");

  const both = headers({ reportSink: { url: SINK }, delivery: "both" });
  assert(
    both["content-security-policy"].includes(`report-uri ${SINK}`),
    "legacy present",
  );
  assert(
    both["content-security-policy"].includes("report-to obs"),
    "modern present",
  );

  // The endpoint name is configurable, and the directive and the header must agree - two names is a sink
  // that receives nothing.
  const named = headers({
    reportSink: { url: SINK, endpointName: "obs-v2" },
    delivery: "reporting-api",
  });
  assert(
    named["content-security-policy"].includes("report-to obs-v2"),
    "named directive",
  );
  assertEqual(named["reporting-endpoints"], `obs-v2="${SINK}"`, "named header");
});

Deno.test("obs/headers: no sink means no reporting URL anywhere - the fail-closed case", () => {
  const h = headers();
  const policy = h["content-security-policy"];
  assert(!policy.includes("report-uri"), policy);
  assert(!policy.includes("report-to"), policy);
  assertEqual(h["reporting-endpoints"], undefined, "no endpoint declared");
  assertEqual(
    deliveryInForce(resolveConfig({ kind: "web-service" })),
    "report-uri",
    "in force",
  );
  assert(
    policy.includes("default-src 'none'"),
    "the policy is still emitted",
    policy,
  );
});

Deno.test("obs/headers: an app directive map cannot smuggle in a second reporting URL", () => {
  let caught: unknown;
  try {
    buildSecurityHeaders(
      resolveConfig({
        kind: "web-service",
        reportSink: { url: SINK },
        csp: {
          "default-src": ["'none'"],
          "report-uri": ["https://elsewhere.test/r"],
        },
      }),
    );
  } catch (error) {
    caught = error;
  }
  assert(caught instanceof ObservabilityError, "it is refused");
  assertEqual(
    (caught as ObservabilityError).reason,
    "csp-reporting-directive-owned",
    "reason",
  );
});

Deno.test("obs/headers: NEL is refused on an http sink and emitted on https", () => {
  let caught: unknown;
  try {
    headers({
      reportSink: { url: "http://127.0.0.1:8787/__reports" },
      nel: true,
    });
  } catch (error) {
    caught = error;
  }
  assertEqual(
    (caught as ObservabilityError)?.reason,
    "nel-requires-https",
    "http sink refused",
  );

  const h = headers({
    reportSink: { url: SINK },
    nel: true,
    delivery: "reporting-api",
  });
  const nel = JSON.parse(h["nel"] ?? "{}");
  assertEqual(nel.report_to, "obs", "NEL names the declared endpoint");
  assertEqual(typeof nel.max_age, "number", "NEL carries a max_age");
});

Deno.test("obs/headers: baseline hardening is on every response, not just the app's", () => {
  const h = headers({ reportSink: { url: SINK } });
  assertEqual(h["x-content-type-options"], "nosniff", "nosniff");
  assertEqual(h["referrer-policy"], "no-referrer", "referrer policy");
  assertEqual(h["cross-origin-opener-policy"], "same-origin", "COOP");
  assertEqual(h["x-frame-options"], "DENY", "framing");
  assertEqual(h["cross-origin-resource-policy"], "same-origin", "CORP");
});

Deno.test("obs/headers: the sink route is derived from the sink URL and a root sink is refused", () => {
  assertEqual(sinkRoute(SINK), "/__reports", "route from URL");
  assertEqual(
    sinkRoute("https://app.example.test/collect/csp?x=1"),
    "/collect/csp",
    "query is not part of the route",
  );
  let caught: unknown;
  try {
    sinkRoute("https://app.example.test/");
  } catch (error) {
    caught = error;
  }
  assertEqual(
    (caught as ObservabilityError)?.reason,
    "sink-url-has-no-path",
    "root sink refused",
  );
});

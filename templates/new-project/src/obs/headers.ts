// src/obs/headers.ts — the browser-facing half: an enforced, app-specific CSP plus the reporting wiring
// that makes the CSP's reports actually arrive somewhere.
//
// THE HEADER SET, and why each one is here (Paul, 2026-10-13: "Csp and report-uri headers (all of them
// defined on mdn)"; `fleet-bopq` records the decisions):
//
//   Content-Security-Policy            the enforced policy. App-specific, minimally restrictive.
//   Content-Security-Policy-Report-Only  the ROLLOUT mode. Exactly one of the two is emitted, never both:
//                                      two conflicting policies on one response is not a rollout, it is a
//                                      configuration bug that reports the same violation twice.
//   Reporting-Endpoints                names the sink the Reporting API uses. Emitted whenever a sink
//                                      exists, because it is the modern declaration and costs nothing.
//   report-to                          the CSP directive that references a Reporting-Endpoints name.
//   Report-To                          the DEPRECATED standalone header, emitted exactly when the CSP
//                                      references a group by name - it is the declaration older engines
//                                      resolve that name through, and Reporting-Endpoints is its modern
//                                      spelling. Both name the same URL, so they cannot drift.
//   report-uri                         the legacy CSP directive. Still the one that WORKS here (below).
//   NEL                                Network Error Logging, off by default and refused unless the sink is
//                                      https - a NEL sink that cannot receive is a header that lies.
//   Report-To                          the DEPRECATED standalone header. Emitted in `reporting-api` and
//                                      `both` mode, where the CSP names a group and this is the older
//                                      declaration of it; NOT in `report-uri`-only mode, where no group is in
//                                      play and it would declare one nothing references. A host profile that
//                                      needs it in that mode says so in its `reporting` key.
//
// MEASURED, NOT ASSUMED (see docs/observability.md, "Measured, not assumed"): in Chrome 155 on this fleet's
// headless browser, a policy carrying `report-uri` alone delivered a violation report immediately; the SAME
// page with `report-to` added to the policy delivered NOTHING within 70 s, on navigation away, or on target
// close - Chrome defers to the batched Reporting API and the report is lost. So `report-uri` is the default
// delivery, `reporting-api` is opt-in per host, and `both` is available but documented as measured-broken.
// A comment saying "both is best practice" would have been exactly the sort of uncited claim this template
// exists to stop.

import {
  type CspDelivery,
  ObservabilityError,
  type ResolvedConfig,
} from "./config.ts";

/** The route a sink URL maps to, so the service can serve it without a second source of truth for the
 * path. A sink URL that does not name a path cannot be routed to. */
export function sinkRoute(sinkUrl: string): string {
  const path = new URL(sinkUrl).pathname;
  if (path === "" || path === "/") {
    throw new ObservabilityError(
      "sink-url-has-no-path",
      `the sink ${sinkUrl} has no path: the collector needs its own route, and a sink at the site root ` +
        `would swallow the app's home page`,
    );
  }
  return path;
}

function directivesFor(config: ResolvedConfig): string[] {
  const out: string[] = [];
  for (const [directive, sources] of Object.entries(config.csp)) {
    if (directive === "report-uri" || directive === "report-to") {
      throw new ObservabilityError(
        "csp-reporting-directive-owned",
        `${directive} is owned by this module, not by the app's directive map. Set reportSink (and ` +
          `delivery) instead, so there is exactly one reporting URL in the system.`,
      );
    }
    out.push(`${directive} ${sources.join(" ")}`);
  }
  const sink = config.reportSink;
  if (sink) {
    if (config.delivery === "report-uri" || config.delivery === "both") {
      out.push(`report-uri ${sink.url}`);
    }
    if (config.delivery === "reporting-api" || config.delivery === "both") {
      out.push(`report-to ${endpointName(config)}`);
    }
  }
  return out;
}

function endpointName(config: ResolvedConfig): string {
  return config.reportSink?.endpointName ?? "obs";
}

export function cspHeaderName(mode: ResolvedConfig["mode"]): string {
  return mode === "report-only"
    ? "content-security-policy-report-only"
    : "content-security-policy";
}

/**
 * Build every security header this overlay owns. Throws rather than emit a half-wired set:
 * a CSP that names a reporting URL nobody can reach is worse than one with no reporting at all, because it
 * reads as working (`fleet-bopq`: "never pretend-working TODO URLs").
 */
export function buildSecurityHeaders(
  config: ResolvedConfig,
): Record<string, string> {
  const headers: Record<string, string> = {
    "x-content-type-options": "nosniff",
    "referrer-policy": "no-referrer",
    "cross-origin-opener-policy": "same-origin",
    "cross-origin-resource-policy": "same-origin",
    "x-frame-options": "DENY",
  };
  headers[cspHeaderName(config.mode)] = directivesFor(config).join("; ");
  if (config.reportSink) {
    headers["reporting-endpoints"] = `${
      endpointName(config)
    }="${config.reportSink.url}"`;
    if (config.delivery === "reporting-api" || config.delivery === "both") {
      // The deprecated standalone spelling of the SAME declaration, emitted because the CSP above just
      // referenced the group by name and an engine that predates `Reporting-Endpoints` resolves that name
      // through this header. Measured 2026-10-13: it is present in the browser suite's response and the
      // `report-uri` delivery it rides alongside still arrives - the thing that does NOT deliver is the CSP
      // carrying `report-to` AND `report-uri` as directives (below), which is why `both` is not the default.
      headers["report-to"] = JSON.stringify({
        group: endpointName(config),
        max_age: 86_400,
        endpoints: [{ url: config.reportSink.url }],
      });
    }
    if (config.nel) {
      if (!config.reportSink.url.startsWith("https://")) {
        throw new ObservabilityError(
          "nel-requires-https",
          "NEL is only honoured in a secure context, so an http:// sink silently collects nothing. Give " +
            "the sink an https URL, or leave nel off (docs/observability.md).",
        );
      }
      headers["nel"] = JSON.stringify({
        report_to: endpointName(config),
        max_age: 86_400,
        include_subdomains: false,
      });
    }
  } else if (config.delivery === "reporting-api") {
    // Belt and braces: resolveConfig already refuses this, and the refusal is asserted by the suite.
    throw new ObservabilityError(
      "report-sink-missing",
      "delivery is reporting-api but no reportSink is configured; there is no URL to declare",
    );
  }
  return headers;
}

/** The delivery actually in force, for the health report and for docs. */
export function deliveryInForce(config: ResolvedConfig): CspDelivery {
  return config.reportSink ? config.delivery : "report-uri";
}

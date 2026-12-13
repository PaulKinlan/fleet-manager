// src/obs/config.ts — the one place the observability overlay's knobs are declared, and the place the
// artefact KIND is written down at scaffold time.
//
// WHY A KIND (`fleet-bopq`, the ADR behind this file): the fleet's reporting rules are not the same for a
// web service, a worker/CLI, and a library. A web service must emit browser reporting headers and expose a
// collector; a non-web service has the trace/health/monitor contract but emits no browser headers at all;
// a library must ship no server, no collector and no headers, and be inert unless a caller opts in.
// The KIND placeholder is substituted by `bin/fleet scaffold --kind <kind>`, so the decision is made in the repo ADR
// and recorded HERE, where every module can read it - not in a comment somebody has to trust.
//
// The value is written into the source, not read from the environment: a scaffold whose kind can change at
// run time is a scaffold that can be a web service in staging and a library in production, and the tests
// below would then be asserting nothing about either.

/** The three artefact kinds the fleet recognises (`fleet-bopq`). */
export type ArtefactKind = "web-service" | "non-web-service" | "library";

export const ARTEFACT_KINDS: readonly ArtefactKind[] = [
  "web-service",
  "non-web-service",
  "library",
];

/**
 * The default environment reader. It SWALLOWS a permission error rather than throwing, and that is a
 * deliberate trade: a process running without `--allow-env` (a unit test, an embedded runtime) genuinely has no
 * commit to report, and the health route's designed answer for that is `commitSource: "unknown"` plus a
 * `version:no-commit` reason - a report of what is true, not a crash before the route can report anything.
 * Measured: without this, every suite that builds a runtime without injecting `env` died with
 * `NotCapable: Requires env access to "GIT_SHA"`.
 */
export function safeEnv(name: string): string | undefined {
  try {
    return Deno.env.get(name);
  } catch {
    return undefined;
  }
}

/** Substituted by the scaffold. Changing it is a deliberate edit, not configuration. */
export const ARTEFACT_KIND: string = "{{KIND}}";

/**
 * The artefact's own name, substituted by the scaffold, so the health route can say WHAT is serving and not
 * only which commit (`fleet-rs5x`: version information is one of the facts the route must carry). Written into
 * the source for the same reason the kind is: a name a process has to look up at run time is a name that is
 * missing exactly when it is needed.
 */
export const ARTEFACT_NAME: string = "{{PROJECT}}";

export function isArtefactKind(v: string): v is ArtefactKind {
  return (ARTEFACT_KINDS as readonly string[]).includes(v);
}

/**
 * How the CSP report reaches the sink. MEASURED, and the measurement is why this is a choice at all:
 * Chrome 155 in this fleet delivers `report-uri` reports immediately, but a policy that carries BOTH
 * `report-uri` and `report-to` delivered NOTHING within 70 s - Chrome defers to the batched Reporting API
 * and the report is discarded. So `reporting-api` is opt-in per host profile, and the default is the path
 * that actually arrives. Evidence: docs/observability.md ("Measured, not assumed").
 */
export type CspDelivery = "report-uri" | "reporting-api" | "both";

/** Exactly one of the two CSP headers is emitted - never both. `fleet-bopq`. */
export type CspMode = "enforce" | "report-only";

/** An error a caller can branch on: `reason` is a stable token, `message` is for a human. */
export class ObservabilityError extends Error {
  readonly reason: string;
  constructor(reason: string, message: string) {
    super(message);
    this.name = "ObservabilityError";
    this.reason = reason;
  }
}

export interface ReportSink {
  /** Absolute http(s) URL the browser posts to. A relative one is refused: report directives are resolved
   * against the document, and a sink that silently depends on the page's origin is a sink that stops
   * working the moment the app is served from a second host. */
  readonly url: string;
  /** The name `Reporting-Endpoints` declares and the `report-to` directive references. */
  readonly endpointName?: string;
}

export interface AdminConfig {
  /**
   * The admin credential. Absent means the admin view is DISABLED (503), never open - an admin view with no
   * credential configured must not be reachable at all (`fleet-rs5x`: "denial of unauthenticated admin").
   */
  readonly token?: string;
  readonly sessionMinutes?: number;
  readonly maxSessions?: number;
}

export interface Limits {
  /** Bounded storage: at most this many events, and at most this many bytes, retained. */
  readonly maxEvents?: number;
  readonly maxBytes?: number;
  /** A single report POST larger than this is rejected rather than parsed. */
  readonly maxReportBytes?: number;
  /** Reports accepted from a single POST; a batch bigger than this is truncated and counted as a gap. */
  readonly maxReportsPerPost?: number;
}

export interface ObservabilityConfig {
  readonly kind: string;
  readonly reportSink?: ReportSink;
  readonly delivery?: CspDelivery;
  readonly mode?: CspMode;
  /** The app's OWN CSP directives. Directives are added, never replaced, so an app can tighten them. */
  readonly csp?: Readonly<Record<string, readonly string[]>>;
  /** Network Error Logging. Off by default: it needs a secure context and a sink (see docs). */
  readonly nel?: boolean;
  readonly admin?: AdminConfig;
  readonly limits?: Limits;
  /** The app's semantic version, for the health route. Falls back to OBS_VERSION/APP_VERSION, then 0.0.0. */
  readonly version?: string;
  /** How old the deployed build may be before /health calls it stale. 0/undefined means age is not judged. */
  readonly commitMaxAgeMs?: number;
  /** Injected clock. Every duration the store records comes from here, so a suite can assert on time
   * without asserting on the machine's clock (docs/speed.md P3). */
  readonly now?: () => number;
}

export interface ResolvedConfig {
  readonly kind: ArtefactKind;
  readonly reportSink?: ReportSink;
  readonly delivery: CspDelivery;
  readonly mode: CspMode;
  readonly csp: Readonly<Record<string, readonly string[]>>;
  readonly nel: boolean;
  readonly admin: Required<AdminConfig>;
  readonly limits: Required<Limits>;
  readonly version?: string;
  readonly commitMaxAgeMs: number;
  readonly now: () => number;
}

/**
 * A minimally restrictive, app-specific default. `'none'` everywhere with `'self'` only where a page
 * genuinely needs it, and `base-uri`/`frame-ancestors`/`object-src` locked - the point is that a lane has to
 * WIDEN this deliberately, with a source, rather than start from `*` and tighten later.
 */
export const DEFAULT_CSP: Readonly<Record<string, readonly string[]>> = {
  "default-src": ["'none'"],
  "script-src": ["'self'"],
  "style-src": ["'self'"],
  "img-src": ["'self'"],
  "connect-src": ["'self'"],
  "base-uri": ["'none'"],
  "object-src": ["'none'"],
  "frame-ancestors": ["'none'"],
  "form-action": ["'self'"],
};

export const DEFAULT_LIMITS: Required<Limits> = {
  maxEvents: 500,
  maxBytes: 256 * 1024,
  maxReportBytes: 64 * 1024,
  maxReportsPerPost: 20,
};

/** A wildcard source is refused rather than clamped: silently narrowing it would hide the mistake, and a
 * CSP that means `*` is not a CSP (`fleet-rs5x`: "app-specific CSP"). */
const FORBIDDEN_SOURCES = new Set(["*", "data:", "http:", "https:", "blob:"]);

function assertHttpUrl(what: string, url: string): void {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    throw new ObservabilityError(
      `${what}-not-absolute`,
      `${what} must be an absolute http(s) URL; got ${
        JSON.stringify(url)
      }. A relative reporting URL is ` +
        `resolved against the document, so it stops working from a second origin.`,
    );
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new ObservabilityError(
      `${what}-not-http`,
      `${what} must be http or https; got ${parsed.protocol}`,
    );
  }
}

function validateCsp(
  csp: Readonly<Record<string, readonly string[]>>,
): Readonly<Record<string, readonly string[]>> {
  if (!csp["default-src"]) {
    throw new ObservabilityError(
      "csp-without-default-src",
      "the policy has no default-src: without it every unspecified directive is unrestricted, which is " +
        "the opposite of 'minimally restrictive'",
    );
  }
  for (const [directive, sources] of Object.entries(csp)) {
    // Refused HERE as well as in headers.ts: the config layer is where a lane looks first, and a rule
    // that only fires when a response header is finally built is a rule that survives until the first
    // response - which is how a second reporting URL gets into a system.
    if (directive === "report-uri" || directive === "report-to") {
      throw new ObservabilityError(
        "csp-reporting-directive-owned",
        `${directive} is owned by the observability overlay, not by the app's directive map. Set ` +
          `reportSink (and delivery) instead, so there is exactly one reporting URL in the system.`,
      );
    }
    if (!Array.isArray(sources) || sources.length === 0) {
      throw new ObservabilityError(
        "csp-empty-directive",
        `${directive} has no sources; omit the directive instead`,
      );
    }
    for (const source of sources) {
      if (FORBIDDEN_SOURCES.has(source)) {
        throw new ObservabilityError(
          "csp-wildcard-source",
          `${directive} includes ${source}; this overlay refuses a wildcard. Name the origins the app ` +
            `actually uses, or omit the directive and inherit default-src.`,
        );
      }
    }
  }
  return csp;
}

export function resolveConfig(config: ObservabilityConfig): ResolvedConfig {
  if (!isArtefactKind(config.kind)) {
    throw new ObservabilityError(
      "unknown-kind",
      `kind ${JSON.stringify(config.kind)} is not one of ${
        ARTEFACT_KINDS.join(", ")
      }. It is substituted ` +
        `by 'fleet scaffold --kind' and recorded in docs/adr/.`,
    );
  }
  const delivery = config.delivery ?? "report-uri";
  const mode = config.mode ?? "enforce";
  if (config.reportSink) {
    assertHttpUrl("reportSink.url", config.reportSink.url);
  }
  // FAIL CLOSED: a reporting directive with no reachable sink is a header nobody can act on, and the
  // browser will post the report into the void (`fleet-bopq`: "never pretend-working TODO URLs").
  if (
    delivery !== "both" && delivery !== "report-uri" &&
    delivery !== "reporting-api"
  ) {
    throw new ObservabilityError(
      "unknown-delivery",
      `delivery ${
        JSON.stringify(delivery)
      } is not report-uri, reporting-api or both`,
    );
  }
  if (config.nel && !config.reportSink) {
    throw new ObservabilityError(
      "nel-without-sink",
      "NEL requires a ReportingEndpoints sink; set reportSink or leave nel off",
    );
  }
  // The inverse of the sink rule, and the one that catches a half-finished wiring: a delivery mode was
  // chosen but no sink exists, so the header would name a URL nobody can reach. Fail closed here rather
  // than letting `headers.ts` decide what to do about an impossible configuration.
  if (config.delivery !== undefined && !config.reportSink) {
    throw new ObservabilityError(
      "report-sink-missing",
      `delivery '${config.delivery}' was chosen but no reportSink is configured: a reporting directive ` +
        `must name a reachable sink (fleet-bopq)`,
    );
  }
  const admin: Required<AdminConfig> = {
    token: config.admin?.token ?? "",
    sessionMinutes: config.admin?.sessionMinutes ?? 30,
    maxSessions: config.admin?.maxSessions ?? 50,
  };
  if (admin.token !== "" && admin.token.length < 16) {
    throw new ObservabilityError(
      "admin-token-too-short",
      "the admin token must be at least 16 characters; a short one is guessable and the view it guards " +
        "contains every traced event",
    );
  }
  return {
    kind: config.kind,
    reportSink: config.reportSink,
    delivery,
    mode,
    csp: validateCsp(config.csp ?? DEFAULT_CSP),
    nel: config.nel ?? false,
    admin,
    limits: { ...DEFAULT_LIMITS, ...(config.limits ?? {}) },
    version: config.version,
    // 0 = not judged. A bound nobody set must not flip a healthy service to degraded: the deploy that wants
    // staleness judged sets OBS_COMMIT_MAX_AGE_MS (or the config), which is the deploy that knows how often it
    // ships.
    commitMaxAgeMs: config.commitMaxAgeMs ?? 0,
    now: config.now ?? (() => Date.now()),
  };
}

/** The kind this repo was scaffolded as, resolved. Throws if the placeholder was never substituted. */
export function repoConfig(
  config: Omit<ObservabilityConfig, "kind"> = {},
): ResolvedConfig {
  return resolveConfig({ ...config, kind: ARTEFACT_KIND });
}

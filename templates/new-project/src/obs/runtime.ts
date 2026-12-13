// src/obs/runtime.ts — the shared runtime every artefact kind builds: store, tracer, health and the report
// collector, wired once, so no kind can accidentally get a different store or a different redaction point.
//
// `fleet-bopq` splits the fleet's artefacts three ways — web service, non-web service, library — and says
// what each must do. What they share is this file: tracing, health, bounded redacted storage. What only a
// web service gets is `./headers.ts` and `./service.ts`, and a non-web service or library simply does not
// import them. That is the mechanism: the difference is which modules are composed, not a runtime flag
// somebody can flip.

import {
  ARTEFACT_NAME,
  type ArtefactKind,
  type ObservabilityConfig,
  ObservabilityError,
  resolveConfig,
  type ResolvedConfig,
  safeEnv,
} from "./config.ts";
import { type HealthReport, healthReport } from "./health.ts";
import { adoptCorrelationId, type IdScope } from "./ids.ts";
import {
  createReportIngest,
  type IngestResult,
  type ReportIngest,
} from "./reports.ts";
import { createStore, type Snapshot, type Store } from "./store.ts";
import { startTrace, type Trace } from "./trace.ts";
import {
  type ClientInfo,
  type ReadinessCheck,
  resolveVersion,
  type ServerInfo,
  serverInfo,
  type VersionInfo,
} from "./version.ts";

export interface Runtime {
  readonly config: ResolvedConfig;
  readonly store: Store;
  readonly reports: ReportIngest;
  /** WHAT IS SERVING: resolved from the deployment at construction, so every report and log line agrees. */
  readonly version: VersionInfo;
  /** Start a traced unit of work. `inbound` is an untrusted `x-correlation-id`; see `adoptCorrelationId`. */
  trace(scope: IdScope, inbound?: string | null): Trace;
  /** When the process started, and (from it) the runtime environment. Recomputed per call: uptime moves. */
  server(): ServerInfo;
  /**
   * The health document. `client` is supplied by the HTTP surface and is absent for a worker, and `readiness`
   * by whoever owns the dependencies - a route that answers without either is still answering, and says so.
   */
  health(input?: {
    readonly client?: ClientInfo;
    readonly readiness?: readonly ReadinessCheck[];
  }): HealthReport;
  snapshot(): Snapshot;
  /** Collect a report from a non-HTTP source (a queue, a file, a worker). Same collector, same limits. */
  ingestReport(input: {
    contentType: string | null;
    body: string;
    receivedBy: string;
  }): IngestResult;
  /** The HTTP entry point to the SAME collector: it reads the body itself, with a bound, so an anonymous
   * client cannot make this process hold a body whose size the client chose (`readBoundedBody`). */
  ingestReportStream(input: {
    contentType: string | null;
    body: ReadableStream<Uint8Array> | null;
    declaredLength?: number;
    receivedBy: string;
  }): Promise<IngestResult>;
}

export function createRuntime(
  config: ObservabilityConfig,
  env: (name: string) => string | undefined = safeEnv,
): Runtime {
  const resolved = resolveConfig(config);
  // Resolved ONCE, at construction: a commit that changed between two calls to /health would make the route
  // unusable as a deploy check, which is the one job it has (`fleet-rs5x`).
  const version = resolveVersion({
    name: ARTEFACT_NAME,
    version: resolved.version,
    env,
    now: resolved.now(),
  });
  const startedAt = resolved.now();
  const maxAgeRaw = env("OBS_COMMIT_MAX_AGE_MS") ?? "";
  const parsedMaxAge = /^\d+$/.test(maxAgeRaw.trim())
    ? Number(maxAgeRaw.trim())
    : 0;
  const commitMaxAgeMs = resolved.commitMaxAgeMs || parsedMaxAge;
  const store = createStore(
    {
      maxEvents: resolved.limits.maxEvents,
      maxBytes: resolved.limits.maxBytes,
    },
    resolved.now,
  );
  const reports = createReportIngest(store, {
    maxReportBytes: resolved.limits.maxReportBytes,
    maxReportsPerPost: resolved.limits.maxReportsPerPost,
  });
  return {
    config: resolved,
    store,
    reports,
    trace(scope, inbound) {
      // A caller's correlation id is validated against our format before it is written anywhere.
      const adopted = adoptCorrelationId(inbound, scope);
      if (adopted.rejected) store.gap(`correlation:${adopted.rejected}`);
      return startTrace(store, scope, adopted.id, resolved.now);
    },
    version,
    server: () => serverInfo({ startedAt, now: resolved.now(), env }),
    health: (input) => {
      const server = serverInfo({ startedAt, now: resolved.now(), env });
      return healthReport(store, resolved.kind as ArtefactKind, {
        version,
        server,
        client: input?.client,
        readiness: input?.readiness,
        commitMaxAgeMs,
        // Only a deployment is asked to identify itself: see `versionProblems` for why this is a signal rather
        // than a blanket rule ("an unidentifiable deploy is a finding; a fresh checkout is not").
        requireCommit: server.env === "production",
      });
    },
    snapshot: () => store.snapshot(),
    ingestReport: (input) => reports.ingest(input),
    ingestReportStream: (input) => reports.ingestStream(input),
  };
}

/** A library must be inert unless a caller opts in, so this is the ONLY way a library builds a runtime: no
 * ambient singleton, no module-level store, no instrumentation the caller did not ask for
 * (`fleet-bopq`: "Libraries expose an opt-in telemetry callback/adapter and run without instrumentation by
 * default"). */
export function createOptInRuntime(
  kind: ArtefactKind,
  telemetry: boolean,
  config: Omit<ObservabilityConfig, "kind"> = {},
  env?: (name: string) => string | undefined,
): Runtime | undefined {
  if (kind === "library" && !telemetry) return undefined;
  return createRuntime({ ...config, kind }, env);
}

/** The web-only modules are composed by `./service.ts`; anything else asking for the browser contract gets a
 * refusal with a reason rather than a header set that does nothing.
 *
 * An ASSERTION function, not a plain check: `ARTEFACT_KIND` arrives as a `string` (the scaffold substitutes
 * its value into the source), so this is also what narrows it to the one kind that has a browser contract. */
export function assertWebService(kind: string): asserts kind is "web-service" {
  if (kind !== "web-service") {
    throw new ObservabilityError(
      "browser-headers-require-web-service",
      `kind is '${kind}': a non-web service or library emits no browser reporting headers and serves no ` +
        `admin view (fleet-bopq). Use createRuntime/trace/health, and see docs/observability.md.`,
    );
  }
}

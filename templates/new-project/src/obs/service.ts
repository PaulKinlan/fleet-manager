// src/obs/service.ts — the web-service composition: one request in, one traced response out, with the
// collector, the private admin view and the security headers all wired to the same store.
//
// This is the only file that imports `./headers.ts` and `./admin.ts`, and it refuses to build for any kind
// other than `web-service` (`fleet-bopq`: "non-web services do not emit browser headers"). A non-web service
// uses `createRuntime` from `./runtime.ts` and gets tracing plus health with no HTTP surface at all.
//
// THE ORDER OF WORK, because it is the part that is easy to get wrong:
//   1. adopt or mint the correlation id (never trust the inbound one - `./ids.ts`);
//   2. open the trace, so even a request the app 500s on is traced;
//   3. route: collector, admin, then the app;
//   4. emit the response with the security headers on EVERY response, not just the app's - a 404 with no CSP
//      is a 404 whose error page can load anything;
//   5. close the trace with the status and the duration, in a `finally` so a throw still closes it.

import {
  ARTEFACT_KIND,
  type ArtefactKind,
  type ObservabilityConfig,
} from "./config.ts";
import { safeEnv } from "./config.ts";
import { buildSecurityHeaders, sinkRoute } from "./headers.ts";
import { type Admin, createAdmin } from "./admin.ts";
import { assertWebService, createRuntime, type Runtime } from "./runtime.ts";
import type { Trace } from "./trace.ts";
import type { HealthReport } from "./health.ts";
import { clientInfo, newAddressSalt, type ReadinessCheck } from "./version.ts";
import { redactText } from "./redact.ts";

export type EnvReader = (name: string) => string | undefined;

/** `content-length` as a number, or `undefined` when it is absent or unparseable. It is a HINT and nothing
 * more: the collector's bounded read is what makes an oversized body safe, and a header can be absent or
 * wrong under chunked encoding. It is worth reading anyway because it refuses the body an anonymous client
 * sized without reading a single chunk of it. */
function contentLength(req: Request): number | undefined {
  const raw = req.headers.get("content-length");
  if (raw === null) return undefined;
  const value = Number(raw);
  return Number.isFinite(value) && value >= 0 ? value : undefined;
}

export interface RequestContext {
  readonly correlationId: string;
  readonly trace: Trace;
  readonly runtime: Runtime;
}

export type AppHandler = (
  req: Request,
  ctx: RequestContext,
) => Response | Promise<Response>;

export interface ServiceOptions {
  /** Everything except `kind`, which comes from the scaffold (see `ARTEFACT_KIND`). */
  readonly config?: Omit<ObservabilityConfig, "kind">;
  /** The app's own handler. Anything the observability routes do not own is handed to it. */
  readonly app?: AppHandler;
  /** Injected so a suite never reads the real environment (docs/speed.md P1/P3). */
  readonly env?: EnvReader;
  /**
   * The app's DEPENDENCY checks, for /health. Readiness is the app's knowledge - the module cannot know
   * whether a database is reachable - so it is asked, and a failing check appears in `reasons` as
   * `readiness:<name>` (`fleet-rs5x`: "other health information", not a bare 200 with no body).
   */
  readonly readiness?: () =>
    | readonly ReadinessCheck[]
    | Promise<readonly ReadinessCheck[]>;
}

export interface ObservabilityService {
  readonly runtime: Runtime;
  readonly kind: ArtefactKind;
  readonly sinkPath: string;
  health(): HealthReport;
  fetch(req: Request): Promise<Response>;
}

export function createObservabilityService(
  options: ServiceOptions = {},
): ObservabilityService {
  const env = options.env ?? safeEnv;
  // One salt per process (or the deployment's, so correlation survives a restart). See `newAddressSalt` for why
  // an unsalted address hash would protect nobody.
  const addressSalt = newAddressSalt(env);

  /**
   * An error message on its way into a PUBLIC document. Redaction first, then a bound, then a flat single line:
   * a driver's message is where a connection string hides, and a newline in it would let the text forge a line
   * in a log that reads this document.
   */
  const redactMessage = (message: string): string =>
    redactText(message, 200).replace(/[\r\n]+/g, " ");
  const given = options.config ?? {};
  // The sink is deployable configuration, so the environment is the first place it is looked for: a project
  // that has to edit and redeploy source to point a collector at the right origin will not point it at all.
  const sinkUrl = given.reportSink?.url ?? env("OBS_REPORT_SINK");
  const token = given.admin?.token ?? env("OBS_ADMIN_TOKEN") ?? "";
  // The kind is the scaffold's, not the caller's: `options.config` deliberately cannot override it, so a
  // web-service composition cannot be built into a repo that chose another kind. The refusal lives in
  // `assertWebService` and is called HERE rather than duplicated, so the unit tier can exercise it without
  // depending on which kind this tree was scaffolded with (review finding, fleet-rs5x).
  const kind = ARTEFACT_KIND;
  assertWebService(kind);
  const runtime = createRuntime({
    ...given,
    kind,
    reportSink: sinkUrl
      ? { url: sinkUrl, endpointName: given.reportSink?.endpointName }
      : undefined,
    admin: { ...(given.admin ?? {}), token },
  }, env);
  const securityHeaders = buildSecurityHeaders(runtime.config);
  const path = runtime.config.reportSink
    ? sinkRoute(runtime.config.reportSink.url)
    : "/__reports";
  const admin: Admin = createAdmin(runtime.config, () => ({
    health: runtime.health(),
    snapshot: runtime.snapshot(),
  }));

  const decorate = (res: Response, correlationId: string): Response => {
    const headers = new Headers(res.headers);
    for (const [name, value] of Object.entries(securityHeaders)) {
      headers.set(name, value);
    }
    headers.set("x-correlation-id", correlationId);
    return new Response(
      res.status === 204 || res.status === 304 ? null : res.body,
      {
        status: res.status,
        statusText: res.statusText,
        headers,
      },
    );
  };

  const notFound = (): Response =>
    new Response("not found", {
      status: 404,
      headers: {
        "content-type": "text/plain; charset=utf-8",
        "cache-control": "no-store",
      },
    });

  return {
    runtime,
    kind,
    sinkPath: path,
    health: () => runtime.health(),
    async fetch(req) {
      const inbound = req.headers.get("x-correlation-id");
      const trace = runtime.trace("request", inbound);
      const started = runtime.config.now();
      let status = 500;
      try {
        trace.event("http.request", { method: req.method, url: req.url });
        const url = new URL(req.url);
        let res: Response | undefined;
        if (url.pathname === path) {
          if (req.method !== "POST") {
            res = new Response("method not allowed", {
              status: 405,
              headers: { allow: "POST", "cache-control": "no-store" },
            });
          } else {
            const result = await runtime.ingestReportStream({
              contentType: req.headers.get("content-type"),
              body: req.body,
              declaredLength: contentLength(req),
              receivedBy: trace.correlationId,
            });
            trace.event("report.ingest", { ...result });
            // 204 even on a rejection: the browser must not retry a body we deliberately refused, and the
            // reason is in the gaps, which is where an operator looks.
            res = new Response(null, {
              status: 204,
              headers: { "cache-control": "no-store" },
            });
          }
        }
        // TWO paths, ONE document. `/health` at the ROOT is the route Paul's directive names
        // (`fleet-rs5x`): a health route behind an API prefix is not at the root, and the whole point is that
        // something else can poll it without knowing this app's layout. `/__health` stays as the fleet's
        // internal alias - monitors already pointing at it keep working - and both answer with the same
        // object, so there is no second shape to learn.
        if (
          !res &&
          (url.pathname === "/health" || url.pathname === "/__health") &&
          req.method !== "GET" && req.method !== "HEAD"
        ) {
          // The route OWNS its path the same way the sink and the admin prefix do: a POST to /health is not a
          // health check, and answering it with a document hides the fact that something is posting to it
          // (review finding, fleet-rs5x round 3). HEAD is allowed: it is a GET whose body nobody reads.
          res = new Response("method not allowed", {
            status: 405,
            headers: { allow: "GET, HEAD", "cache-control": "no-store" },
          });
        }
        if (
          !res && (url.pathname === "/health" || url.pathname === "/__health")
        ) {
          let readiness: readonly ReadinessCheck[] = [];
          if (options.readiness) {
            try {
              readiness = await options.readiness();
            } catch (error) {
              // A check that throws is a FAILED check, not a 500 on the health route: the route's job is to
              // report the state of the world, including "the thing that checks the world is broken".
              //
              // The message is REDACTED before it goes out, and that is not belt-and-braces: /health is served
              // without a credential, and a driver's error text is exactly where a connection string lives
              // ("connect ECONNREFUSED postgres://user:pass@host"). The collector already trusts this redactor
              // for report bodies; the health document is a public surface and gets the same treatment
              // (review finding, fleet-rs5x round 3).
              readiness = [{
                name: "readiness",
                ok: false,
                detail: redactMessage(String(error)),
              }];
            }
          }
          res = Response.json(
            runtime.health({
              client: await clientInfo(req, addressSalt),
              readiness,
            }),
            { headers: { "cache-control": "no-store" } },
          );
        }
        if (!res) res = await admin.handle(req);
        if (!res) {
          res = options.app
            ? await options.app(req, {
              correlationId: trace.correlationId,
              trace,
              runtime,
            })
            : notFound();
        }
        status = res.status;
        return decorate(res, trace.correlationId);
      } catch (error) {
        // An exception is a trace fact, not just a log line: the trace is the thing an operator reads after
        // the fact, and a 500 with no event in it is the least useful 500 there is.
        trace.event("http.error", {
          error: error instanceof Error
            ? `${error.name}: ${error.message}`
            : String(error),
        });
        status = 500;
        return decorate(
          new Response("internal error", {
            status: 500,
            headers: {
              "content-type": "text/plain; charset=utf-8",
              "cache-control": "no-store",
            },
          }),
          trace.correlationId,
        );
      } finally {
        runtime.store.counter("requests.total");
        runtime.store.counter(`requests.status.${status}`);
        trace.event("http.response", {
          status,
          durationMs: runtime.config.now() - started,
        });
        trace.end({ status });
      }
    },
  };
}

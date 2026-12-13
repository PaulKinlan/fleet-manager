// tests/integration/obs-service.integration.test.ts — the DEEPER tier for src/obs/service.ts.
//
// This is the same acceptance the browser tier drives, minus the browser: it calls the composition's
// `fetch` with real `Request` objects, so there is no port, no socket and no network permission - and
// therefore nothing here can fail because the machine was busy (docs/speed.md R5/R7, P1/P3).
//
// WHY THE `ignore` GUARDS. The KIND placeholder is substituted by `fleet scaffold --kind`, and it decides
// whether the web composition exists at all (`fleet-bopq`). A suite that ran the web cases against a
// non-web-service scaffold would be asserting behaviour that repo must NOT have, so the cases are guarded
// rather than skipped by hand - and the scaffolded-repo check in tests/project-template.test.sh asserts the
// guards resolve to zero ignored tests for a web service, so "guarded" cannot quietly become "never ran".

import {
  ARTEFACT_KIND,
  ARTEFACT_NAME,
  isArtefactKind,
  ObservabilityError,
} from "../../src/obs/config.ts";
import { createOptInRuntime } from "../../src/obs/runtime.ts";
import {
  type AppHandler,
  createObservabilityService,
} from "../../src/obs/service.ts";
import { SESSION_COOKIE } from "../../src/obs/admin.ts";

const KIND_SUBSTITUTED = isArtefactKind(ARTEFACT_KIND);
const IS_WEB_SERVICE = ARTEFACT_KIND === "web-service";

// A SKIP MUST BE LOUDER THAN A PASS. Every kind-gated test below is `ignore:`d when the kind is not
// `web-service`, and Deno prints an ignored test as a whisper in the middle of the output - so the summary line
// `0 failed` at the end of a full skip reads exactly like the end of a real run. That is the same fail-open
// shape as a health check that cannot tell "not applicable" from "fine": this notice test always runs, never
// fails, and says which of the two situations you are in and what to do about it. (Measured cost: the first run
// of this tier in the raw template reported `1 passed, 0 failed, 17 filtered out` and verified nothing.)
Deno.test({
  name:
    "obs/service: the web-service tier runs here, or SAYS OUT LOUD that it was skipped",
  fn() {
    if (IS_WEB_SERVICE) return;
    const why = KIND_SUBSTITUTED
      ? `ARTEFACT_KIND is "${ARTEFACT_KIND}", which is a real kind but not "web-service"`
      : `ARTEFACT_KIND is still the UNSUBSTITUTED template placeholder, so this file was not scaffolded`;
    console.log(
      [
        "",
        "  ---------------------------------------------------------------------------",
        "  obs/service integration tier: SKIPPED - " + why + ".",
        // fleet-1syg: this sentence claimed EVERY test in the file was ignored, which is false the moment the
        // tree is a real different kind - the composition and library-hook tests run there (measured: "3 passed,
        // 0 failed, 16 ignored"). A banner that overstates a skip is how the next reader learns to distrust the
        // honest part of it, so it now states the shape it is actually in and what a green summary does and does
        // not cover. In the UNSUBSTITUTED template the blunt claim IS true, and it is kept for that case.
        KIND_SUBSTITUTED
          ? "  The web-service tests in this file are IGNORED; the composition and library-hook tests"
          : "  Every test in this file is IGNORED.",
        KIND_SUBSTITUTED
          ? "  still run. A green summary here verifies those, and verifies NOTHING about reporting,"
          : "  A green summary here verifies NOTHING about reporting,",
        "  the admin view, tracing or redaction.",
        "  Run it in a scaffolded tree:  bash bin/fleet scaffold <name> --kind web-service --dir <dir>",
        "  ---------------------------------------------------------------------------",
        "",
      ].join("\n"),
    );
  },
});

const TOKEN = "integration-admin-token-0123456789";
const SINK = "https://app.example.test/__reports";
const TOKEN_IN_URL = "super-secret-in-the-query";
const CREDENTIAL = "sk_live_INTEGRATION_MUST_NOT_LEAK";

// The measured Chrome 155 payload shape, with a credential in the query string and one in the body, because
// those are the two places a real report carries one (docs/observability.md).
const LEGACY_REPORT = JSON.stringify({
  "csp-report": {
    "document-uri":
      `https://app.example.test/page?token=${TOKEN_IN_URL}&page=2`,
    "violated-directive": "script-src-elem",
    "effective-directive": "script-src-elem",
    disposition: "enforce",
    "blocked-uri": "inline",
    "source-file": "https://app.example.test/",
    "line-number": 1,
    authorization: `Bearer ${CREDENTIAL}`,
    "x-api-key": CREDENTIAL,
  },
});

const REPORTING_API_BATCH = JSON.stringify([{
  type: "csp-violation",
  age: 3,
  url: "https://app.example.test/page",
  body: {
    "document-uri": "https://app.example.test/page",
    "effective-directive": "script-src-elem",
    "blocked-uri": "inline",
    disposition: "report",
  },
}]);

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

function fixture(
  overrides: Record<string, unknown> = {},
  app?: AppHandler,
  deployment: Record<string, string> = {},
) {
  const env = new Map<string, string>([
    ["OBS_REPORT_SINK", SINK],
    ["OBS_ADMIN_TOKEN", TOKEN],
    ...Object.entries(deployment),
  ]);
  return createObservabilityService({
    app,
    env: (name) => env.get(name),
    config: {
      reportSink: { url: SINK },
      admin: { token: TOKEN },
      ...overrides,
    },
  });
}

const req = (path: string, init: RequestInit = {}): Request =>
  new Request(`https://app.example.test${path}`, init);

Deno.test({
  name:
    "obs/service: the reporter posts both payload types to one sink, and both are accepted",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const service = fixture();
    for (
      const [payloadType, body] of [
        ["application/csp-report", LEGACY_REPORT],
        ["application/reports+json", REPORTING_API_BATCH],
      ]
    ) {
      const res = await service.fetch(
        req(service.sinkPath, {
          method: "POST",
          headers: { "content-type": payloadType },
          body,
        }),
      );
      // 204 even for a rejection: the browser must not retry a body we deliberately refused, and the reason
      // belongs in the gaps, which is where an operator looks.
      assertEqual(res.status, 204, `${payloadType} status`);
      assertEqual(
        res.headers.get("cache-control"),
        "no-store",
        `${payloadType} cache`,
      );
    }
    const health = service.health();
    assertEqual(health.reports.accepted, 2, "accepted");
    assertEqual(
      health.reports.byPayloadType["application/csp-report"],
      1,
      "csp-report counted",
    );
    assertEqual(
      health.reports.byPayloadType["application/reports+json"],
      1,
      "reports+json counted",
    );
  },
});

Deno.test({
  name:
    "obs/service: the sink refuses a wrong method and counts what it could not parse",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const service = fixture();
    const get = await service.fetch(req(service.sinkPath));
    assertEqual(get.status, 405, "GET on the sink");
    assertEqual(get.headers.get("allow"), "POST", "Allow header");

    const junk = await service.fetch(
      req(service.sinkPath, {
        method: "POST",
        headers: { "content-type": "text/plain" },
        body: "hello",
      }),
    );
    assertEqual(
      junk.status,
      204,
      "junk is accepted as a delivery and refused as content",
    );
    assertEqual(service.health().reports.rejected, 1, "rejected is visible");
    assertEqual(
      service.runtime.snapshot().gaps["report:unsupported-content-type"],
      1,
      "the reason is a named gap",
    );
    assertEqual(
      service.health().status,
      "ok",
      "and it does not degrade a healthy service",
    );
  },
});

Deno.test({
  name:
    "obs/service: a correlation id is minted, adopted when valid, and replaced when it is not",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const service = fixture();
    const fresh = await service.fetch(req("/__health"));
    const minted = fresh.headers.get("x-correlation-id") ?? "";
    assert(
      /^req-[0-9a-f]{32}$/.test(minted),
      "a request id is minted and returned",
      minted,
    );

    const inbound = "req-" + "a".repeat(32);
    const adopted = await service.fetch(
      req("/__health", { headers: { "x-correlation-id": inbound } }),
    );
    assertEqual(
      adopted.headers.get("x-correlation-id"),
      inbound,
      "a valid id continues the chain",
    );

    // A caller-supplied header is attacker-controlled input and never reaches a log or a response unchanged.
    // (The value below is header-legal but not our format. A newline CANNOT be put in a Request header at all
    // - measured: `new Request` throws `TypeError: Invalid header value` - so asserting on that shape here
    // would be testing Deno's fetch, not our validation.)
    const hostileValue = "req-" + "Z".repeat(32);
    const hostile = await service.fetch(
      req("/__health", {
        headers: { "x-correlation-id": hostileValue },
      }),
    );
    const replaced = hostile.headers.get("x-correlation-id") ?? "";
    assert(replaced !== hostileValue, "a hostile id is not echoed");
    assert(
      /^req-[0-9a-f]{32}$/.test(replaced),
      "it is replaced with ours",
      replaced,
    );
    assertEqual(
      service.runtime.snapshot().gaps["correlation:malformed"],
      1,
      "and the rejection is recorded",
    );
  },
});

Deno.test({
  name:
    "obs/service: the security headers are on EVERY response, not just the app's",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const service = fixture({}, () =>
      new Response("<h1>app</h1>", {
        status: 200,
        headers: { "content-type": "text/html; charset=utf-8" },
      }));
    const responses: Array<[string, Response]> = [
      ["app 200", await service.fetch(req("/"))],
      [
        "not found 404",
        await service.fetch(req("/nope", { method: "DELETE" })),
      ],
      ["health 200", await service.fetch(req("/__health"))],
      [
        "sink 204",
        await service.fetch(
          req(service.sinkPath, {
            method: "POST",
            headers: { "content-type": "application/csp-report" },
            body: LEGACY_REPORT,
          }),
        ),
      ],
      [
        "admin 401",
        await service.fetch(req("/__admin/data")),
      ],
    ];
    for (const [label, res] of responses) {
      const policy = res.headers.get("content-security-policy");
      assert(
        policy !== null,
        `${label} carries an enforced CSP`,
        JSON.stringify(res.status),
      );
      assert(
        policy!.includes(`report-uri ${SINK}`),
        `${label} wires the sink`,
        policy ?? "",
      );
      assertEqual(
        res.headers.get("x-content-type-options"),
        "nosniff",
        `${label} nosniff`,
      );
      assertEqual(
        res.headers.get("referrer-policy"),
        "no-referrer",
        `${label} referrer`,
      );
      assertEqual(
        res.headers.get("reporting-endpoints"),
        `obs="${SINK}"`,
        `${label} endpoints`,
      );
      assert(
        res.headers.get("x-correlation-id") !== null,
        `${label} is traceable`,
      );
    }
  },
});

Deno.test({
  name:
    "obs/service: the app's handler gets the trace, and its work is in the same store",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    let seen = "";
    const service = fixture({}, (request, ctx) => {
      seen = ctx.correlationId;
      ctx.trace.span(
        "app.render",
        { path: new URL(request.url).pathname },
        () => "ok",
      );
      return new Response("app", { headers: { "content-type": "text/plain" } });
    });
    const res = await service.fetch(req("/dashboard"));
    assertEqual(res.status, 200, "app response");
    assertEqual(
      res.headers.get("x-correlation-id"),
      seen,
      "the app saw the request's id",
    );
    const spans = service.runtime.snapshot().events.filter((e) =>
      e.name === "app.render"
    );
    assertEqual(spans.length, 1, "the app's span is in the store");
    assertEqual(
      spans[0].correlationId,
      seen,
      "under the request's correlation id",
    );
    assertEqual(spans[0].fields.outcome, "ok", "with its outcome");
    // The request's own lifecycle is traced around it, in the same store.
    const names = service.runtime.snapshot().events.map((e) => e.name);
    assertEqual(
      names.filter((n) => n === "http.request").length,
      1,
      "the request is traced",
    );
    assertEqual(
      names.filter((n) => n === "http.response").length,
      1,
      "the response is traced",
    );
  },
});

Deno.test({
  name:
    "obs/service: a throwing app is a traced 500 that still carries the headers",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const service = fixture({}, () => {
      throw new RangeError("app exploded");
    });
    const res = await service.fetch(req("/boom"));
    assertEqual(res.status, 500, "status");
    assert(
      res.headers.get("content-security-policy") !== null,
      "a 500 is not an exemption",
    );
    const errors = service.runtime.snapshot().events.filter((e) =>
      e.name === "http.error"
    );
    assertEqual(errors.length, 1, "the throw is a trace event");
    assertEqual(
      errors[0].fields.error,
      "RangeError: app exploded",
      "with the error in it",
    );
    assertEqual(
      service.health().status,
      "ok",
      "an app error does not degrade the observability store",
    );
  },
});

Deno.test({
  name:
    "obs/service: the admin view is denied without a credential and never leaks report contents",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const service = fixture();
    await service.fetch(
      req(service.sinkPath, {
        method: "POST",
        headers: { "content-type": "application/csp-report" },
        body: LEGACY_REPORT,
      }),
    );

    const unauth = await service.fetch(req("/__admin/data"));
    assertEqual(unauth.status, 401, "the JSON API is 401");
    const body = await unauth.text();
    assert(!body.includes("script-src-elem"), "no report contents leak", body);
    assert(!body.includes(TOKEN_IN_URL), "no report URL leaks", body);
    assert(!body.includes(CREDENTIAL), "no credential leaks", body);
    assert(
      !body.includes("authorization"),
      "and the denial does not even name the report's fields",
      body,
    );

    const form = await service.fetch(req("/__admin"));
    assertEqual(form.status, 200, "the sign-in form is served");
    const formBody = await form.text();
    assert(
      !formBody.includes("script-src-elem"),
      "and it carries no report data either",
    );

    const authorised = await service.fetch(
      req("/__admin/data", { headers: { authorization: `Bearer ${TOKEN}` } }),
    );
    assertEqual(authorised.status, 200, "the authorised call works");
    const data = await authorised.text();
    assert(
      data.includes("script-src-elem"),
      "the authorised view shows the violation",
      data.slice(0, 300),
    );
    assert(
      !data.includes(TOKEN_IN_URL),
      "and still not the token from the URL",
      data,
    );
    assert(!data.includes(CREDENTIAL), "and still not the credential", data);
    // POSITIVE, not merely absent: the field must have been KEPT and its redaction must be VISIBLE. Asserting
    // only the absence is what let a field the normaliser had dropped pass as a field that was redacted
    // (review finding, fleet-rs5x - `redact.ts` could have been deleted and the suite stayed green).
    assert(
      data.includes("authorization") && data.includes("x-api-key"),
      "the report fields that carried the credential are stored, not silently dropped",
      data.slice(0, 400),
    );
    assert(
      data.includes("[redacted]"),
      "and their values were redacted in place rather than omitted",
      data.slice(0, 400),
    );
    assert(
      data.includes("[redacted]"),
      "with the redaction visible rather than silent",
    );
  },
});

Deno.test({
  name:
    "obs/service: the sign-in flow issues a session cookie that reads the view",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const service = fixture();
    const bad = await service.fetch(
      req("/__admin/session", { method: "POST", body: "token=wrong" }),
    );
    assertEqual(bad.status, 401, "a wrong credential is refused");

    const good = await service.fetch(
      req("/__admin/session", { method: "POST", body: `token=${TOKEN}` }),
    );
    assertEqual(good.status, 303, "a right credential redirects");
    const cookie = (good.headers.get("set-cookie") ?? "").split(";")[0];
    assert(
      cookie.startsWith(`${SESSION_COOKIE}=`),
      "it is our session cookie",
      cookie,
    );
    const page = await service.fetch(req("/__admin", { headers: { cookie } }));
    assertEqual(page.status, 200, "the session reads the dashboard");
    assert(
      (await page.text()).includes("<table"),
      "and the dashboard has data for it",
    );
  },
});

Deno.test({
  name:
    "obs/service: the admin view is DISABLED, not open, when no credential is configured",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const service = createObservabilityService({
      env: (name) => (name === "OBS_REPORT_SINK" ? SINK : undefined),
      config: { reportSink: { url: SINK } },
    });
    const res = await service.fetch(req("/__admin/data"));
    assertEqual(res.status, 503, "503, not 200 and not 401");
    assert(!(await res.text()).includes("[redacted]"), "and no data");
    // Whereas the sink and health still work: a missing admin credential is not a broken service.
    assertEqual(
      (await service.fetch(req("/__health"))).status,
      200,
      "health still works",
    );
  },
});

Deno.test({
  name:
    "obs/service: a non-web-service scaffold has no browser composition at all (fleet-bopq)",
  ignore: !KIND_SUBSTITUTED || IS_WEB_SERVICE,
  fn() {
    let caught: unknown;
    try {
      createObservabilityService({ env: () => undefined });
    } catch (error) {
      caught = error;
    }
    assert(caught instanceof ObservabilityError, "it is refused");
    assertEqual(
      (caught as ObservabilityError).reason,
      "browser-headers-require-web-service",
      "with a reason a caller can branch on",
    );
  },
});

// -----------------------------------------------------------------------------------------------------------
// /health AT THE ROOT, AND THE COMMIT THAT SAYS WHAT IS SERVING.
//
// Paul's directive on `fleet-rs5x`: the route must be at the root, carry version information, client and server
// information and the commit version, and "other health information" rather than a bare 200 - and the
// acceptance is a test that FAILS when the commit is absent or stale, DRIVEN AGAINST THE REAL ROUTE. These
// cases call the composition's fetch with a real Request, so they exercise the route the deploy will expose,
// not a builder function.
// -----------------------------------------------------------------------------------------------------------

const DEPLOYED_COMMIT = "9f1c2b7e5a4d3c2b1a0f9e8d7c6b5a4938271605";
const OTHER_COMMIT = "1111111222222223333333344444444555555556";
const PROD = { OBS_ENV: "production", GIT_SHA: DEPLOYED_COMMIT };

/** The document /health answers with. Typed, so a field rename is a compile error rather than a `any` read. */
interface HealthBody {
  readonly status: string;
  readonly reasons: readonly string[];
  readonly version: {
    readonly name: string;
    readonly version: string;
    readonly commit: string;
    readonly commitSource: string;
    readonly commitKey: string | null;
    readonly builtAt: string | null;
    readonly ageMs: number | null;
  };
  readonly server: {
    readonly runtime: string;
    readonly env: string;
    readonly startedAt: string;
    readonly uptimeMs: number;
  };
  readonly client?: {
    readonly userAgent: string | null;
    readonly acceptLanguage: string | null;
    readonly addressHash: string | null;
  };
  readonly readiness: {
    readonly ready: boolean;
    readonly checks: readonly {
      readonly name: string;
      readonly ok: boolean;
      readonly detail?: string;
    }[];
  };
}

async function health(
  service: { fetch(req: Request): Promise<Response> },
  headers: Record<string, string> = {},
): Promise<HealthBody> {
  const res = await service.fetch(req("/health", { headers }));
  assertEqual(res.status, 200, "/health is served");
  return await res.json() as HealthBody;
}

Deno.test({
  name:
    "obs/service: /health is at the ROOT and reports the commit the deployment is serving",
  ignore: !IS_WEB_SERVICE,
  fn: async () => {
    const service = fixture({ version: "1.4.2" }, undefined, {
      ...PROD,
      OBS_BUILT_AT: "2026-10-13T09:00:00Z",
    });
    const body = await health(service, {
      "user-agent": "fleet-deploy-check/1.0",
      "x-forwarded-for": "203.0.113.7, 10.0.0.1",
      "accept-language": "en-GB",
    });
    // THE DEPLOY CHECK. A checker compares what it deployed with what is answering; if this field moves, that
    // comparison is the only thing that catches a rollback or a stale instance.
    assertEqual(body.version.commit, DEPLOYED_COMMIT, "the served commit");
    assertEqual(body.version.commitSource, "env", "and where it came from");
    // ...and WHICH key it came from: five keys all report the source `env`, so the source alone cannot tell an
    // operator which variable to fix when the commit is stale - the key is the actionable half of the answer.
    assertEqual(body.version.commitKey, "GIT_SHA", "and which key named it");
    assertEqual(body.version.version, "1.4.2", "the app's version");
    assertEqual(body.version.name, ARTEFACT_NAME, "the artefact names itself");
    assertEqual(body.version.builtAt, "2026-10-13T09:00:00.000Z", "built at");
    assert(
      typeof body.version.ageMs === "number" && body.version.ageMs >= 0,
      "and how long ago that was",
      JSON.stringify(body.version.ageMs),
    );
    assertEqual(
      body.status,
      "ok",
      "a deployment that can identify itself is healthy",
    );
    assertEqual(body.reasons.length, 0, "with no reasons");
    // server information
    assert(
      body.server.runtime.startsWith("deno/"),
      "the runtime that answered",
      body.server.runtime,
    );
    assertEqual(body.server.env, "production", "the environment");
    assertEqual(typeof body.server.startedAt, "string", "when it started");
    assert(body.server.uptimeMs >= 0, "and its uptime");
    // client information: the REQUESTER's, bounded, and never an address
    assert(
      !!body.client,
      "the route answers a REQUEST, so the requester's own details are present",
    );
    assertEqual(
      body.client?.userAgent,
      "fleet-deploy-check/1.0",
      "the caller's user agent",
    );
    assertEqual(body.client?.acceptLanguage, "en-GB", "the caller's language");
    assert(
      typeof body.client?.addressHash === "string" &&
        body.client.addressHash.length === 12,
      "a short hash of the caller's address",
      String(body.client?.addressHash),
    );
    assert(
      !JSON.stringify(body).includes("203.0.113.7"),
      "the raw address is never echoed back",
    );
    // readiness is a shape even when the app has no dependencies to report
    assertEqual(body.readiness.ready, true, "ready");
    assertEqual(body.readiness.checks.length, 0, "with no checks registered");
  },
});

Deno.test({
  name:
    "obs/service: /__health is the same document as /health, not a second shape",
  ignore: !IS_WEB_SERVICE,
  fn: async () => {
    const service = fixture({}, undefined, PROD);
    const root = await health(service);
    const res = await service.fetch(req("/__health"));
    assertEqual(res.status, 200, "the alias is served");
    const alias = await res.json() as HealthBody;
    assertEqual(
      alias.version.commit,
      root.version.commit,
      "the alias reports the same commit",
    );
    assertEqual(
      alias.server.runtime,
      root.server.runtime,
      "and the same runtime",
    );
    assertEqual(
      JSON.stringify(Object.keys(alias).sort()),
      JSON.stringify(Object.keys(root).sort()),
      "with the same fields, because there is one document",
    );
  },
});

Deno.test({
  name:
    "obs/service: a DEPLOYMENT that cannot identify its commit is degraded - the assertion a deploy check makes",
  ignore: !IS_WEB_SERVICE,
  fn: async () => {
    // No GIT_SHA, but the environment says this is production: the route must not pretend it knows.
    const unknown = await health(
      fixture({}, undefined, { OBS_ENV: "production" }),
    );
    assertEqual(
      unknown.version.commit,
      "",
      "no commit is reported rather than a made-up one",
    );
    assertEqual(
      unknown.version.commitSource,
      "unknown",
      "and the source says so",
    );
    assertEqual(
      unknown.status,
      "degraded",
      "which is a finding in a deployment",
    );
    assert(
      unknown.reasons.includes("version:no-commit"),
      "with a machine-readable reason",
      JSON.stringify(unknown.reasons),
    );
  },
});

Deno.test({
  name:
    "obs/service: a STALE build is degraded when the deployment sets a bound",
  ignore: !IS_WEB_SERVICE,
  fn: async () => {
    const now = Date.parse("2026-10-13T12:00:00Z");
    const body = await health(fixture({ now: () => now }, undefined, {
      ...PROD,
      OBS_BUILT_AT: "2026-10-01T00:00:00Z",
      OBS_COMMIT_MAX_AGE_MS: String(24 * 60 * 60 * 1000),
    }));
    assertEqual(
      body.version.ageMs,
      now - Date.parse("2026-10-01T00:00:00Z"),
      "the age in ms",
    );
    assertEqual(body.status, "degraded", "twelve days against a one-day bound");
    assert(
      body.reasons.includes("version:stale"),
      "with the staleness named",
      JSON.stringify(body.reasons),
    );
    // And the same deployment inside the bound is healthy: the finding is the AGE, not the build.
    const fresh = await health(fixture({ now: () => now }, undefined, {
      ...PROD,
      OBS_BUILT_AT: "2026-10-13T06:00:00Z",
      OBS_COMMIT_MAX_AGE_MS: String(24 * 60 * 60 * 1000),
    }));
    assertEqual(
      fresh.status,
      "ok",
      "six hours against a one-day bound is fine",
    );
  },
});

Deno.test({
  name:
    "obs/service: a deploy check can tell WHICH revision is serving - a mismatch is visible, not silent",
  ignore: !IS_WEB_SERVICE,
  fn: async () => {
    const serving = await health(fixture({}, undefined, PROD));
    const checking = await health(fixture({}, undefined, {
      OBS_ENV: "production",
      GIT_SHA: OTHER_COMMIT,
    }));
    assert(
      serving.version.commit !== checking.version.commit,
      "two different deployments report different commits",
    );
    // The check itself, in one line: this is what a deploy verifier asserts, and it fails when the instance
    // answering is not the revision that was deployed.
    assert(
      checking.version.commit !== DEPLOYED_COMMIT,
      "and a stale instance FAILS the comparison rather than passing quietly",
    );
  },
});

Deno.test({
  name:
    "obs/service: readiness comes from the app, and a failing or throwing check is reported not fatal",
  ignore: !IS_WEB_SERVICE,
  fn: async () => {
    const failing = createObservabilityService({
      env: (
        name,
      ) => (name === "OBS_ENV"
        ? "production"
        : name === "GIT_SHA"
        ? DEPLOYED_COMMIT
        : undefined),
      config: { admin: { token: TOKEN } },
      readiness:
        () => [{ name: "database", ok: false, detail: "connection refused" }],
    });
    const body = await health(failing);
    assertEqual(
      body.readiness.ready,
      false,
      "a failing dependency is not ready",
    );
    assertEqual(body.readiness.checks[0].name, "database", "and is named");
    assert(
      body.reasons.includes("readiness:database"),
      "with a reason a monitor can alert on",
      JSON.stringify(body.reasons),
    );

    const throwing = createObservabilityService({
      env: () => undefined,
      config: { admin: { token: TOKEN } },
      readiness: () => {
        throw new Error("probe exploded");
      },
    });
    const res = await throwing.fetch(req("/health"));
    // The route's job is to report the state of the world, including "the thing that checks the world is
    // broken": a failing probe must not turn /health into a 500, or nothing can tell you why.
    assertEqual(res.status, 200, "a throwing check still answers");
    const thrown = await res.json() as HealthBody;
    assertEqual(thrown.readiness.ready, false, "as not ready");
    assert(
      String(thrown.readiness.checks[0].detail).includes("probe exploded"),
      "with the failure carried",
      JSON.stringify(thrown.readiness.checks),
    );
  },
});

Deno.test({
  name:
    "obs/service: a library exposes the SAME version facts through its hook, with no route to serve them",
  ignore: !KIND_SUBSTITUTED,
  fn: () => {
    const runtime = createOptInRuntime(
      "library",
      true,
      {},
      (
        name,
      ) => (name === "GIT_SHA"
        ? DEPLOYED_COMMIT
        : name === "OBS_ENV"
        ? "production"
        : undefined),
    )!;
    // fleet-bopq: a library has no HTTP surface, so there is no /health to fetch - and the same facts are what
    // the observability hook hands back, which is the whole point of sharing the builder.
    const report = runtime.health();
    assertEqual(
      report.version?.commit,
      DEPLOYED_COMMIT,
      "the library reports the same commit",
    );
    assertEqual(
      report.server?.runtime.startsWith("deno/"),
      true,
      "and the same runtime facts",
    );
    assertEqual(report.kind, "library", "as a library");
    assertEqual(
      "fetch" in runtime,
      false,
      "and it has no route to serve, by construction",
    );
  },
});

Deno.test({
  name:
    "obs/service: /health owns its path - a non-GET is refused, and a thrown check is redacted",
  ignore: !IS_WEB_SERVICE,
  fn: async () => {
    const service = fixture({}, undefined, PROD);

    // The route owns /health the way the sink and the admin prefix own theirs: answering a POST with a document
    // would hide that something is posting to it (review finding, round 3).
    for (const method of ["POST", "PUT", "DELETE", "PATCH"]) {
      const res = await service.fetch(req("/health", { method }));
      assertEqual(res.status, 405, `${method} /health is refused`);
      assertEqual(
        res.headers.get("allow"),
        "GET, HEAD",
        `${method} names what is allowed`,
      );
    }
    const read = await service.fetch(req("/health", { method: "GET" }));
    assertEqual(read.status, 200, "and GET still answers");
    const head = await service.fetch(req("/health", { method: "HEAD" }));
    assertEqual(
      head.status,
      200,
      "as does HEAD, which is a GET whose body nobody reads",
    );

    // A readiness check that throws must not carry a credential into a document served without one.
    const leaking = createObservabilityService({
      env: () => undefined,
      config: { admin: { token: TOKEN } },
      readiness: () => {
        throw new Error(
          "connect ECONNREFUSED postgres://appuser:s3cr3t-password@db.internal:5432/prod",
        );
      },
    });
    const res = await leaking.fetch(req("/health"));
    assertEqual(res.status, 200, "the route still answers");
    const body = await res.json() as HealthBody;
    const detail = body.readiness.checks[0]?.detail ?? "";
    assert(
      !detail.includes("s3cr3t-password"),
      "the password in the driver's message is NOT in the public document",
      detail,
    );
    assert(
      detail.includes("connect ECONNREFUSED") && detail.includes("db.internal"),
      "and the diagnosis survives, so the operator is not left blind",
      detail,
    );
  },
});

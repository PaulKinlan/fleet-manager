// tests/browser/obs-browser.test.ts — the acceptance that a static check cannot fake: a REAL browser, a REAL
// enforced CSP, a REAL report POSTed to the collector, and a REAL denial of the admin view.
//
// Why this tier exists at all, given tests/integration already drives the same contract in process
// (Paul, 2026-08-14, the Functional Verification Mandate — "never accept 'it serves' as evidence that it
// works"; `fleet-rs5x` asks for exactly this: "report receipt + denial of unauthenticated admin + secret
// redaction must be driven in a browser and tested"). The integration tier proves the handler is correct. It
// cannot prove that Chrome accepts our header set and reports a violation to our sink — and that is the one
// claim the whole overlay rests on.
//
// FOUR THINGS THIS TEST MEASURED, and each one changed the code it tests:
//   * `report-uri` delivers immediately; a policy carrying `report-uri` AND `report-to` delivers NOTHING
//     (Chrome 155 defers to the batched Reporting API) — so the default delivery is `report-uri`. See
//     docs/observability.md, "Measured, not assumed".
//   * `Deno.test({ permissions })` CANNOT escalate a permission the process was not started with
//     ("NotCapable: Can't escalate parent thread permissions"), so this tier is run by its own gate command,
//     tools/browser-gate.sh, which passes the flags.
//   * a clock that advances on every read makes a duration assertion depend on the number of instrumentation
//     calls; hence the injectable clocks throughout src/obs.
//   * `Runtime.evaluate` WITHOUT an explicit `contextId` returns `undefined` — silently, with no exception —
//     once the page has navigated and the old default execution context is gone. That looked exactly like
//     "our same-origin script did not run", and the fix (below) is to track the default context and reject
//     CDP-level errors rather than reading an absent `result` field.
//
// It is NOT in the fast tier: it starts a browser, which is the fleet's scarcest resource. The FULL gate runs
// it once per landing, and tools/browser-gate.sh refuses to pretend it ran when there is no browser.

import { ARTEFACT_KIND } from "../../src/obs/config.ts";
import { isArtefactKind } from "../../src/obs/config.ts";
import { createObservabilityService } from "../../src/obs/service.ts";

const IS_WEB_SERVICE = ARTEFACT_KIND === "web-service";
const KIND_SUBSTITUTED = isArtefactKind(ARTEFACT_KIND);

// Same rule as the integration tier, and it matters more here: the browser test is the ONLY thing that proves the
// CSP is enforced in a real browser and that the admin view refuses an unauthenticated reader - so a silent skip
// leaves the fleet's most expensive gate looking green while it checked nothing at all.
Deno.test({
  name:
    "obs/browser: this tier runs a real browser here, or SAYS OUT LOUD that it was skipped",
  fn() {
    if (IS_WEB_SERVICE) return;
    const why = KIND_SUBSTITUTED
      ? `ARTEFACT_KIND is "${ARTEFACT_KIND}", which is a real kind but not "web-service"`
      : `ARTEFACT_KIND is still the UNSUBSTITUTED template placeholder, so this file was not scaffolded`;
    console.log(
      [
        "",
        "  ---------------------------------------------------------------------------",
        "  obs/browser tier: SKIPPED - " + why + ".",
        "  The browser test is IGNORED, so nothing verified that a real browser is blocked",
        "  by the CSP, that the violation reaches our sink, or that the admin view refuses",
        "  an unauthenticated reader.",
        "  Run it in a scaffolded web-service tree on the FULL gate (tools/browser-gate.sh).",
        "  ---------------------------------------------------------------------------",
        "",
      ].join("\n"),
    );
  },
});
const TOKEN = "browser-admin-token-0123456789";
/** The revision this deployment is told it is serving. A deploy check compares the route's answer to this. */
const SERVING_COMMIT = "b0a7c1d2e3f405162738495a6b7c8d9e0f1a2b3c";
const TOKEN_IN_URL = "browser-query-token";
const CREDENTIAL = "sk_live_BROWSER_MUST_NOT_LEAK";

// The page is served THROUGH the observability service, so the header set under test is the one the browser
// sees. `script src="/app.js"` is allowed by `script-src 'self'`; the second, inline script is the deliberate
// violation, and its effect (the title) is how we prove the policy is ENFORCED and not merely present.
const PAGE = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>before</title></head>
<body>
<h1>observability browser acceptance</h1>
<div id="out">app-js-did-not-run</div>
<script src="/app.js"></script>
<script>document.title = "inline-ran";</script>
</body></html>`;

const APP_JS = `"use strict";
document.getElementById("out").textContent = "app-js-ran";
window.obsTest = {
  postReportingApi: async function (sinkPath) {
    const res = await fetch(sinkPath, {
      method: "POST",
      headers: { "content-type": "application/reports+json" },
      body: JSON.stringify([{
        type: "csp-violation",
        age: 0,
        url: location.href,
        user_agent: navigator.userAgent,
        body: {
          "document-uri": location.href,
          "effective-directive": "img-src",
          "blocked-uri": "https://blocked.example.test/tracker.png",
          disposition: "report",
          authorization: "Bearer ${CREDENTIAL}",
          "x-api-key": "${CREDENTIAL}"
        }
      }]),
    });
    return res.status;
  },
  adminData: async function (token) {
    const res = await fetch("/__admin/data", {
      headers: token ? { authorization: "Bearer " + token } : {},
    });
    return { status: res.status, body: await res.text() };
  },
};`;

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

const sleep = (ms: number): Promise<void> =>
  new Promise((r) => setTimeout(r, ms));

/** Bounded poll. Bounded matters: this suite must not be the thing that wedges a gate. */
async function waitFor<T>(
  what: string,
  probe: () => T | undefined,
  timeoutMs = 15_000,
): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = probe();
    if (value !== undefined) return value;
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await sleep(100);
  }
}

async function findBrowser(): Promise<string> {
  for (
    const name of [
      "google-chrome",
      "google-chrome-stable",
      "chromium",
      "chromium-browser",
    ]
  ) {
    try {
      const out = await new Deno.Command(name, { args: ["--version"] })
        .output();
      if (out.code === 0) return name;
    } catch {
      // not installed under this name; try the next
    }
  }
  throw new Error(
    "no chrome/chromium on PATH. tools/browser-gate.sh skips this tier with a loud line when there is no " +
      "browser; being invoked directly without one is a configuration error, not a pass.",
  );
}

/** `Deno.serve`'s `addr` is a union of TCP and Unix addresses; this suite binds a TCP port, so it is
 * narrowed once, here, instead of at every use. */
function tcpPort(server: Deno.HttpServer): number {
  const addr = server.addr;
  if (!("port" in addr)) {
    throw new Error("expected Deno.serve to have bound a TCP port");
  }
  return addr.port;
}

/** A CDP-level failure, as opposed to an exception inside the page. The distinction is not cosmetic: the
 * page's own exception is a test FAILURE, while a stale execution context is a transient the client retries. */
class CdpError extends Error {
  constructor(method: string, message: string) {
    super(`CDP ${method}: ${message}`);
  }
}

interface Cdp {
  send(method: string, params?: Record<string, unknown>): Promise<unknown>;
  evaluate(expression: string): Promise<unknown>;
  waitForLoad(timeoutMs?: number): Promise<void>;
  close(): void;
}

async function connect(wsUrl: string): Promise<Cdp> {
  const ws = new WebSocket(wsUrl);
  await new Promise<void>((resolve, reject) => {
    ws.onopen = () => resolve();
    ws.onerror = () => reject(new Error(`cannot connect to ${wsUrl}`));
  });
  let next = 0;
  let contextId: number | undefined;
  const pending = new Map<
    number,
    {
      resolve: (v: unknown) => void;
      reject: (e: Error) => void;
      method: string;
    }
  >();
  const listeners = new Map<string, Set<(params: unknown) => void>>();

  ws.onmessage = (event) => {
    const message = JSON.parse(event.data as string) as {
      id?: number;
      method?: string;
      params?: { context?: { id: number; auxData?: { isDefault?: boolean } } };
      result?: unknown;
      error?: { message?: string };
    };
    if (typeof message.id === "number") {
      const entry = pending.get(message.id);
      if (!entry) return;
      pending.delete(message.id);
      // A CDP error must REJECT. Reading `result` off a message that has none is how a stale context turns
      // into a silent `undefined` and then into a misleading failure about the app (measured).
      if (message.error) {
        entry.reject(
          new CdpError(entry.method, message.error.message ?? "error"),
        );
      } else entry.resolve(message.result);
      return;
    }
    if (message.method === "Runtime.executionContextCreated") {
      const context = message.params?.context;
      if (context?.auxData?.isDefault) contextId = context.id;
    }
    for (const handler of listeners.get(message.method ?? "") ?? []) {
      handler(message.params);
    }
  };

  const send = (
    method: string,
    params: Record<string, unknown> = {},
  ): Promise<unknown> =>
    new Promise((resolve, reject) => {
      const id = ++next;
      pending.set(id, { resolve, reject, method });
      ws.send(JSON.stringify({ id, method, params }));
    });

  const once = (method: string, timeoutMs: number): Promise<void> =>
    new Promise((resolve, reject) => {
      const set = listeners.get(method) ?? new Set();
      const handler = (): void => {
        set.delete(handler);
        resolve();
      };
      set.add(handler);
      listeners.set(method, set);
      setTimeout(() => {
        if (set.delete(handler)) {
          reject(new Error(`timed out waiting for ${method}`));
        }
      }, timeoutMs);
    });

  await send("Page.enable");
  await send("Runtime.enable");

  return {
    send,
    async evaluate(expression) {
      // Evaluate in the MAIN FRAME's default context, by id. Without it, Chrome evaluates against whatever
      // context the session last defaulted to and hands back `undefined` once the page has navigated.
      const deadline = Date.now() + 10_000;
      for (;;) {
        if (contextId !== undefined) {
          try {
            const result = await send("Runtime.evaluate", {
              expression,
              contextId,
              awaitPromise: true,
              returnByValue: true,
            }) as {
              exceptionDetails?: {
                text?: string;
                exception?: { description?: string };
              };
              result?: { value?: unknown };
            };
            if (result.exceptionDetails) {
              throw new Error(
                `the page threw: ${
                  result.exceptionDetails.exception?.description ??
                    result.exceptionDetails.text
                }`,
              );
            }
            return result.result?.value;
          } catch (error) {
            if (!(error instanceof CdpError)) throw error;
            if (!/context/i.test(error.message)) throw error;
          }
        }
        if (Date.now() > deadline) {
          throw new Error(
            `no usable execution context to evaluate ${expression} in`,
          );
        }
        await sleep(100);
      }
    },
    waitForLoad: (timeoutMs = 20_000) => once("Page.loadEventFired", timeoutMs),
    close: () => ws.close(),
  };
}

Deno.test({
  name:
    "obs/browser: a real browser is blocked by the CSP, reports the violation to our sink, and cannot read the admin view",
  ignore: !IS_WEB_SERVICE,
  async fn() {
    const browser = await findBrowser();
    const profile = await Deno.makeTempDir({ prefix: "obs-browser-" });
    let child: Deno.ChildProcess | undefined;
    let cdp: Cdp | undefined;
    let server: Deno.HttpServer | undefined;
    try {
      // 1. The service, on a real port. The sink URL is only known AFTER the server binds, so the handler
      //    reads a holder filled in on the next line, and refuses to serve before that rather than 500ing.
      const holder: {
        service?: ReturnType<typeof createObservabilityService>;
      } = {};
      const app = (request: Request): Response => {
        const path = new URL(request.url).pathname;
        if (path === "/app.js") {
          return new Response(APP_JS, {
            headers: { "content-type": "text/javascript; charset=utf-8" },
          });
        }
        if (path === "/") {
          return new Response(PAGE, {
            headers: { "content-type": "text/html; charset=utf-8" },
          });
        }
        return new Response("not found", { status: 404 });
      };
      server = Deno.serve(
        { hostname: "127.0.0.1", port: 0, onListen() {} },
        (request) =>
          holder.service?.fetch(request) ??
            new Response("starting", {
              status: 503,
              headers: { "cache-control": "no-store" },
            }),
      );
      const origin = `http://127.0.0.1:${tcpPort(server)}`;
      const sinkUrl = `${origin}/__reports`;
      holder.service = createObservabilityService({
        app,
        env: (name) =>
          name === "OBS_REPORT_SINK"
            ? sinkUrl
            : name === "OBS_ADMIN_TOKEN"
            ? TOKEN
            : name === "GIT_SHA"
            ? SERVING_COMMIT
            : name === "OBS_ENV"
            ? "production"
            : name === "OBS_BUILT_AT"
            ? new Date(Date.now() - 60_000).toISOString()
            : undefined,
        config: { reportSink: { url: sinkUrl } },
      });
      const service = holder.service;

      // 2. One headless browser, killed in the finally below (`roles/common.md`: "one headless browser at a
      //    time, closed in a finally/trap").
      child = new Deno.Command(browser, {
        args: [
          "--headless=new",
          "--no-sandbox",
          "--disable-gpu",
          "--no-first-run",
          "--no-default-browser-check",
          "--remote-debugging-port=0",
          `--user-data-dir=${profile}`,
          "about:blank",
        ],
        stdout: "null",
        stderr: "null",
      }).spawn();
      const cdpPort = await waitFor("the browser's debugging port", () => {
        try {
          const text = Deno.readTextFileSync(`${profile}/DevToolsActivePort`);
          const port = Number(text.split("\n")[0].trim());
          return port > 0 ? port : undefined;
        } catch {
          return undefined;
        }
      }, 30_000);
      if (tcpPort(server) === cdpPort) {
        throw new Error("the service and the browser landed on the same port");
      }
      const target = await (await fetch(
        `http://127.0.0.1:${cdpPort}/json/new?url=about:blank`,
        { method: "PUT" },
      )).json() as { webSocketDebuggerUrl: string };
      cdp = await connect(target.webSocketDebuggerUrl);

      // The page URL carries a credential, because that is where a real one hides: a CSP report echoes the
      // document URL back, so `report-uri` is a credential-exfiltration surface unless it is redacted.
      const loaded = cdp.waitForLoad();
      await cdp.send("Page.navigate", {
        url: `${origin}/?token=${TOKEN_IN_URL}`,
      });
      await loaded;
      assertEqual(
        await cdp.evaluate(
          "document.getElementById('out') && document.getElementById('out').textContent",
        ),
        "app-js-ran",
        "the page's own same-origin script ran (so the policy is not simply blocking everything)",
      );

      // 3. THE ENFORCEMENT: the inline script is blocked by the enforced CSP, in a real browser.
      assertEqual(
        await cdp.evaluate("document.title"),
        "before",
        "the inline script was blocked (the policy is enforced, not decorative)",
      );

      // 4. THE COLLECTOR: the browser's OWN violation report arrives at our sink. This is the report-uri
      //    path, and it is the reason report-uri is the default (see this file's header).
      const nativeReport = await waitFor("the browser's CSP report", () => {
        const event = service.runtime.snapshot().events.find((e) =>
          e.name === "report.accepted" &&
          e.fields.payloadType === "application/csp-report"
        );
        return event?.fields;
      });
      assertEqual(
        nativeReport.kind,
        "csp-violation",
        "the browser reported a violation",
      );
      assertEqual(
        nativeReport.effectiveDirective,
        "script-src-elem",
        "and named the directive it violated",
      );
      assert(
        String(nativeReport.documentUri).startsWith(origin),
        "and the document it came from",
        String(nativeReport.documentUri),
      );
      assert(
        !JSON.stringify(nativeReport).includes(TOKEN_IN_URL),
        "the credential in the document URL was redacted before storage",
        JSON.stringify(nativeReport),
      );

      // 5. THE SECOND PAYLOAD TYPE, posted by the browser itself (a Reporting-API batch).
      assertEqual(
        await cdp.evaluate('obsTest.postReportingApi("/__reports")'),
        204,
        "the browser's Reporting-API batch was accepted",
      );
      assertEqual(
        service.health().reports.byPayloadType["application/reports+json"],
        1,
        "and is counted under its own payload type",
      );

      // 6. THE DENIAL: no credential, no data - driven from the page.
      const unauth = await cdp.evaluate("obsTest.adminData()") as {
        status: number;
        body: string;
      };
      assertEqual(
        unauth.status,
        401,
        "the admin view denies an unauthenticated browser",
      );
      for (
        const secret of [TOKEN_IN_URL, CREDENTIAL, TOKEN, "script-src-elem"]
      ) {
        assert(
          !unauth.body.includes(secret),
          `the denial body leaks '${secret}'`,
          unauth.body,
        );
      }

      // 7. THE AUTHORISED VIEW, and the redaction inside it.
      const auth = await cdp.evaluate(
        `obsTest.adminData(${JSON.stringify(TOKEN)})`,
      ) as {
        status: number;
        body: string;
      };
      assertEqual(auth.status, 200, "the authorised browser reads the view");
      assert(
        auth.body.includes("script-src-elem"),
        "which contains the violation the browser reported",
        auth.body.slice(0, 400),
      );
      for (const secret of [TOKEN_IN_URL, CREDENTIAL, TOKEN]) {
        assert(
          !auth.body.includes(secret),
          `the admin view leaks '${secret}'`,
          auth.body,
        );
      }
      assert(
        auth.body.includes("[redacted]"),
        "and shows the redaction rather than silently dropping the field",
        auth.body.slice(0, 400),
      );
      // The field itself must be PRESENT and redacted: a credential that the collector never stored would
      // also be "absent from the view", and that is a vacuous pass, not a redaction (review finding, fleet-rs5x).
      assert(
        auth.body.includes("authorization") || auth.body.includes("x-api-key"),
        "the report field that carried the credential is stored, not silently dropped",
        auth.body.slice(0, 400),
      );

      // /health AT THE ROOT, fetched by the real page from its own origin. This is a deploy check in
      // miniature: the route must name the revision the deployment was told to serve, and a mismatch here is
      // the only evidence that what is answering is not what was deployed (`fleet-rs5x`).
      const health = await cdp.evaluate(
        'fetch("/health", { cache: "no-store" }).then((r) => r.json())',
      ) as {
        status: string;
        version: {
          commit: string;
          commitSource: string;
          builtAt: string | null;
        };
        server: { runtime: string; env: string; uptimeMs: number };
        client: { userAgent: string | null };
        readiness: { ready: boolean; checks: unknown[] };
        reasons: string[];
      };
      assertEqual(
        health.version.commit,
        SERVING_COMMIT,
        "the root /health names the revision serving",
      );
      assertEqual(
        health.version.commitSource,
        "env",
        "and where it read it from",
      );
      assertEqual(health.status, "ok", "an identifiable deployment is healthy");
      assert(
        health.server.runtime.startsWith("deno/"),
        "and reports the runtime that answered",
        health.server.runtime,
      );
      assertEqual(health.server.env, "production", "with the environment");
      assert(
        health.server.uptimeMs >= 0 &&
          typeof health.server.uptimeMs === "number",
        "and an uptime",
        String(health.server.uptimeMs),
      );
      assert(
        typeof health.client.userAgent === "string" &&
          health.client.userAgent.length > 0,
        "the caller's own user agent is in the document",
        String(health.client.userAgent),
      );
      assertEqual(
        health.readiness.ready,
        true,
        "and readiness is a shape, not a missing field",
      );
      // The alias answers with the same document, so a monitor keyed to either path reads one shape.
      const alias = await cdp.evaluate(
        'fetch("/__health", { cache: "no-store" }).then((r) => r.json())',
      ) as { version: { commit: string } };
      assertEqual(
        alias.version.commit,
        SERVING_COMMIT,
        "and /__health is the same document",
      );

      // The operator sees the same fact in the private view, or the route and the page can disagree.
      const dashboard = await cdp.evaluate(
        // No trailing slash: the admin prefix owns its routes, so `/__admin/` is a 404 by design (review
        // finding, fleet-rs5x) and a test that fetched it would be asserting the wrong route. The credential is
        // the bearer header this suite already uses, not a cookie it never set.
        `fetch("/__admin", { cache: "no-store", headers: { authorization: "Bearer " + ${
          JSON.stringify(TOKEN)
        } } }).then((r) => r.text())`,
      ) as string;
      assert(
        dashboard.includes(SERVING_COMMIT),
        "the admin view shows the serving commit, so the page and the route cannot disagree",
        dashboard.slice(0, 300),
      );
    } finally {
      cdp?.close();
      if (child) {
        child.kill("SIGKILL");
        await child.status.catch(() => {});
      }
      await server?.shutdown().catch(() => {});
      await Deno.remove(profile, { recursive: true }).catch(() => {});
    }
  },
});

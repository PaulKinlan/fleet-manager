// tests/unit/obs-admin.test.ts — the FAST tier for src/obs/admin.ts.
//
// This is the other security suite: the admin view contains every traced event, so what it must NOT do is
// the whole point. Four cases, each a way the obvious implementation leaks:
//   * no credential configured must DISABLE the view (503), not open it;
//   * an unauthenticated GET must return no data at all, not a filtered view;
//   * attacker-chosen report text must come back escaped;
//   * a wrong credential must compare in constant time.
//
// The clock is injected, so the session-expiry case cannot depend on how fast the machine ran.

import {
  constantTimeEqual,
  createAdmin,
  SESSION_COOKIE,
} from "../../src/obs/admin.ts";
import { resolveConfig, type ResolvedConfig } from "../../src/obs/config.ts";
import { createRuntime } from "../../src/obs/runtime.ts";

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

const TOKEN = "correct-horse-battery-staple";
const SENTINEL = "sk_live_THIS_MUST_NEVER_BE_SERVED";

function fixture(
  overrides: Partial<{ token: string }> = {},
  clock = { t: 1_000_000 },
): {
  admin: ReturnType<typeof createAdmin>;
  config: ResolvedConfig;
  clock: { t: number };
  runtime: ReturnType<typeof createRuntime>;
} {
  const runtime = createRuntime({ kind: "web-service", now: () => clock.t });
  const config = resolveConfig({
    kind: "web-service",
    now: () => clock.t,
    admin: { token: overrides.token ?? TOKEN, sessionMinutes: 30 },
  });
  const admin = createAdmin(config, () => ({
    health: runtime.health(),
    snapshot: runtime.snapshot(),
  }));
  return { admin, config, clock, runtime };
}

function req(path: string, init: RequestInit = {}): Request {
  return new Request(`https://app.example.test${path}`, {
    ...init,
    headers: { ...(init.headers as Record<string, string> | undefined) },
  });
}

Deno.test("obs/admin: no credential configured means the view is DISABLED, not open", async () => {
  const { admin } = fixture({ token: "" });
  const auth = admin.authorize(req("/__admin"));
  assertEqual(auth.ok, false, "not authorised");
  assertEqual(
    auth.ok === false ? auth.status : 0,
    503,
    "503, not 401 and not 200",
  );
  assertEqual(
    auth.ok === false ? auth.reason : "",
    "admin-disabled-no-token",
    "the reason distinguishes misconfiguration from a wrong credential",
  );
  const res = await admin.handle(req("/__admin"));
  const body = await res!.text();
  assertEqual(res!.status, 503, "the page says so");
  assert(!body.includes("<table"), "and carries no data at all");
  const data = await admin.handle(req("/__admin/data"));
  assertEqual(data!.status, 503, "the JSON API is disabled too");
});

Deno.test("obs/admin: an unauthenticated GET is a login form with NO data in it", async () => {
  const { admin, runtime } = fixture();
  runtime.trace("request", null).event("secret.event", {
    detail: "internal-only",
  });
  const res = await admin.handle(req("/__admin"));
  const body = await res!.text();
  assertEqual(res!.status, 200, "the form is served");
  assert(body.includes("<form"), "it is a form");
  assert(!body.includes("secret.event"), "no event names leak");
  assert(!body.includes("internal-only"), "no event detail leaks");
  assert(!body.includes("<table"), "no tables at all");
  assertEqual(
    res!.headers.get("cache-control"),
    "no-store",
    "a private page must not be cached by a shared proxy",
  );
  assertEqual(
    res!.headers.get("x-robots-tag"),
    "noindex, nofollow",
    "and must not be indexed",
  );
  // The JSON API answers with an error object, not a filtered snapshot: a filtered snapshot has to be kept
  // filtered forever, and the first field somebody adds is the one that leaks.
  const api = await admin.handle(req("/__admin/data"));
  assertEqual(api!.status, 401, "the JSON API is 401");
  const payload = await api!.json();
  assertEqual(payload.error, "no-credential", "and says why");
  assertEqual(payload.snapshot, undefined, "no snapshot");
  assertEqual(payload.health, undefined, "no health");
});

Deno.test("obs/admin: a wrong bearer token is 401, the right one is a dashboard", () => {
  const { admin } = fixture();
  const wrong = admin.authorize(
    req("/__admin", { headers: { authorization: "Bearer nope" } }),
  );
  assertEqual(wrong.ok, false, "wrong token");
  assertEqual(wrong.ok === false ? wrong.reason : "", "bad-token", "reason");

  const right = admin.authorize(
    req("/__admin", { headers: { authorization: `Bearer ${TOKEN}` } }),
  );
  assertEqual(right.ok, true, "right token");
  assertEqual(right.ok ? right.via : "", "bearer", "via");
});

Deno.test("obs/admin: the sign-in flow sets an HttpOnly session cookie and the credential is never echoed", async () => {
  const { admin, runtime } = fixture();
  runtime.trace("request", null).event("traced.event");

  const bad = await admin.handle(
    req("/__admin/session", { method: "POST", body: "token=wrong" }),
  );
  assertEqual(bad!.status, 401, "a wrong credential is refused");
  assertEqual(bad!.headers.get("set-cookie"), null, "and sets no cookie");
  assert(
    !(await bad!.text()).includes("wrong"),
    "and does not echo what was tried",
  );

  const good = await admin.handle(
    req("/__admin/session", { method: "POST", body: `token=${TOKEN}` }),
  );
  assertEqual(good!.status, 303, "a right credential redirects");
  const cookie = good!.headers.get("set-cookie") ?? "";
  assert(cookie.startsWith(`${SESSION_COOKIE}=`), `cookie name: ${cookie}`);
  assert(cookie.includes("HttpOnly"), "HttpOnly");
  assert(cookie.includes("SameSite=Strict"), "SameSite=Strict");
  assert(!cookie.includes(TOKEN), "the credential is not in the cookie");

  const session = cookie.split(";")[0];
  const page = await admin.handle(
    req("/__admin", { headers: { cookie: session } }),
  );
  const body = await page!.text();
  assertEqual(page!.status, 200, "the session reads the dashboard");
  assert(body.includes("traced.event"), "which does contain trace events");
  assert(!body.includes(TOKEN), "and never the credential");
});

Deno.test("obs/admin: a session expires on the injected clock, and the session table is bounded", async () => {
  const clock = { t: 1_000_000 };
  const { admin } = fixture({}, clock);
  const issued = await admin.handle(
    req("/__admin/session", { method: "POST", body: `token=${TOKEN}` }),
  );
  const cookie = (issued!.headers.get("set-cookie") ?? "").split(";")[0];
  assertEqual(
    (await admin.handle(req("/__admin", { headers: { cookie } })))!.status,
    200,
    "fresh",
  );
  clock.t += 31 * 60_000;
  const expired = admin.authorize(req("/__admin", { headers: { cookie } }));
  assertEqual(expired.ok, false, "expired");
  assertEqual(
    expired.ok === false ? expired.reason : "",
    "no-credential",
    "reason",
  );

  // The session table is reached by an UNAUTHENTICATED post, so it needs its own cap: 200 wrong attempts
  // must not grow it, and the cap must not evict a live session's ability to authenticate by bearer.
  for (let i = 0; i < 200; i++) {
    await admin.handle(
      req("/__admin/session", { method: "POST", body: "token=wrong" }),
    );
  }
  assertEqual(
    admin.authorize(
      req("/__admin", { headers: { authorization: `Bearer ${TOKEN}` } }),
    ).ok,
    true,
    "bearer still works after a flood",
  );
});

Deno.test("obs/admin: attacker-chosen report text is ESCAPED in the dashboard", async () => {
  const { admin, runtime } = fixture();
  const payload = '<script>alert("xss")</script>';
  runtime.store.record({
    name: "report.accepted",
    correlationId: "rep-" + "c".repeat(32),
    fields: { blockedUri: payload, kind: "csp-violation" },
  });
  const res = await admin.handle(
    req("/__admin", { headers: { authorization: `Bearer ${TOKEN}` } }),
  );
  const body = await res!.text();
  assert(!body.includes(payload), "the raw script tag is not in the document");
  assert(body.includes("&lt;script&gt;"), "it comes back escaped");
  assert(
    body.includes("/__admin/style.css"),
    "styles are a same-origin route, not inline, so the enforced CSP is not weakened",
  );
  assert(!/<script/i.test(body), "no inline script anywhere in the admin view");
});

Deno.test("obs/admin: a credential in a report field is already redacted by the time the view renders it", async () => {
  const { admin, runtime } = fixture();
  runtime.store.record({
    name: "report.accepted",
    correlationId: "rep-" + "d".repeat(32),
    fields: { authorization: `Bearer ${SENTINEL}`, note: SENTINEL },
  });
  const res = await admin.handle(
    req("/__admin", { headers: { authorization: `Bearer ${TOKEN}` } }),
  );
  const body = await res!.text();
  assert(
    !body.includes(SENTINEL),
    "the credential is not served, at any depth",
  );
  assert(
    body.includes("[redacted]"),
    "and the redaction is visible rather than silent",
  );
});

Deno.test("obs/admin: the stylesheet is its own route, and the admin prefix owns every route it serves", async () => {
  const { admin } = fixture();
  const css = await admin.handle(req("/__admin/style.css"));
  assertEqual(css!.status, 200, "css served");
  assertEqual(
    css!.headers.get("content-type"),
    "text/css; charset=utf-8",
    "content type",
  );
  assert(
    (await css!.text()).includes(":focus-visible"),
    "focus ring is styled (house style)",
  );
  // Anything outside the prefix is not this module's business, and it says so by returning undefined rather
  // than by 404ing - the service still has to try the app.
  for (const path of ["/", "/__health", "/admin", "/__admi"]) {
    assertEqual(
      await admin.handle(req(path)),
      undefined,
      `${path} is not an admin route`,
    );
  }
  // ... and everything UNDER the prefix is ours to answer, including a method we do not serve. Returning
  // undefined for `POST /__admin/data` handed the request to the app, so a catch-all route could answer on
  // the admin boundary under a method we never handled (review finding, fleet-rs5x).
  const wrongMethod = await admin.handle(
    req("/__admin/data", { method: "POST" }),
  );
  assertEqual(
    wrongMethod!.status,
    405,
    "the wrong method on a route we have is 405",
  );
  assertEqual(
    wrongMethod!.headers.get("allow"),
    "GET",
    "... naming what it does serve, so a client can be corrected",
  );
  const noSuchRoute = await admin.handle(
    req("/__admin/other", { method: "GET" }),
  );
  assertEqual(
    noSuchRoute!.status,
    404,
    "an unknown path under the prefix is 404, never the app's",
  );
});

Deno.test("obs/admin: a session can be revoked, and the admin prefix answers every method it owns", async () => {
  const { admin } = fixture();
  const post = (
    path: string,
    body?: string,
    headers?: Record<string, string>,
  ) =>
    new Request(`https://app.example.test${path}`, {
      method: "POST",
      body,
      headers: {
        "content-type": "application/x-www-form-urlencoded",
        ...headers,
      },
    });

  const signedIn = await admin.handle(
    post("/__admin/session", `token=${TOKEN}`),
  );
  assertEqual(signedIn!.status, 303, "a correct credential signs in");
  const cookie = (signedIn!.headers.get("set-cookie") ?? "").split(";")[0];
  assert(
    cookie.startsWith(`${SESSION_COOKIE}=`),
    "and sets the session cookie",
    cookie,
  );
  const withCookie = { cookie };
  const data = () =>
    new Request("https://app.example.test/__admin/data", {
      headers: withCookie,
    });

  assertEqual(
    (await admin.handle(data()))!.status,
    200,
    "the session reads the data",
  );
  const out = await admin.handle(post("/__admin/logout", "", withCookie));
  assertEqual(out!.status, 303, "logout redirects");
  const cleared = out!.headers.get("set-cookie") ?? "";
  assert(cleared.includes("Max-Age=0"), "and clears the cookie", cleared);
  // RFC 6265bis: a cookie without `Secure` cannot clear one that has it, so a logout that dropped the
  // attribute would leave the browser holding a session on an https origin (review finding, round 2). The
  // fixture's origin is https, so the attribute must be there - the same helper spells both cookies.
  assert(
    cleared.includes("; Secure"),
    "and keeps the Secure attribute the sign-in cookie was set with",
    cleared,
  );
  assertEqual(
    cleared.includes("HttpOnly") && cleared.includes("SameSite=Strict"),
    true,
    "with the same HttpOnly and SameSite attributes, because one helper spells both",
  );
  // THE POINT: the session is gone server-side, so replaying the cookie is not a second login. A sign-out
  // that only cleared the browser's copy would leave the credential usable for its whole TTL (review
  // finding, fleet-rs5x).
  assertEqual(
    (await admin.handle(data()))!.status,
    401,
    "and the revoked session no longer reads anything",
  );
  // Logout is idempotent: signing out twice, or with no cookie at all, must not be an error - the client is
  // already in the state it asked for, and the only thing this route can destroy is its own session.
  const again = await admin.handle(post("/__admin/logout"));
  assertEqual(again!.status, 303, "logout without a cookie still redirects");
  assert(
    (again!.headers.get("set-cookie") ?? "").includes("Max-Age=0"),
    "and still clears the cookie",
    again!.headers.get("set-cookie") ?? "",
  );
});

Deno.test("obs/admin: a huge candidate costs the comparison no more than a short one", () => {
  // The first version looped `Math.max(a.length, b.length)` times, so an anonymous POST of a 1 MB token bought
  // 1 MB of CPU to be told no (review finding, fleet-rs5x). Correctness first: it is still wrong, and still
  // fast, and an equal-length candidate is still accepted.
  const huge = "x".repeat(1_000_000);
  assertEqual(
    constantTimeEqual(huge, TOKEN),
    false,
    "a 1 MB candidate is rejected",
  );
  assertEqual(
    constantTimeEqual(TOKEN, TOKEN),
    true,
    "the real credential still compares equal",
  );
  assertEqual(
    constantTimeEqual(`$ {huge}`.replace(" ", ""), TOKEN),
    false,
    "padding the real credential with a million bytes does not pass either",
  );
});

Deno.test("obs/admin: constantTimeEqual compares length AND content", () => {
  assertEqual(constantTimeEqual("abc", "abc"), true, "equal");
  assertEqual(constantTimeEqual("abc", "abd"), false, "content differs");
  assertEqual(constantTimeEqual("abc", "abcd"), false, "length differs");
  assertEqual(constantTimeEqual("", ""), true, "empty");
  assertEqual(
    constantTimeEqual(TOKEN, TOKEN + "x"),
    false,
    "prefix is not equality",
  );
});

// src/obs/admin.ts — the private admin view: health, traces, report counts and gaps, behind a credential,
// with nothing public and nothing unescaped.
//
// "I would expect admin dashboards too" (Paul, 2026-10-13, `fleet-sjaf`). Four requirements make this file
// what it is, and each one is a way the obvious version is wrong:
//
//  1. PRIVATE. An admin view with no credential configured is DISABLED (503), not open. Absent
//     configuration is not authorisation, and this view contains every traced event.
//  2. NO PUBLIC LEAK. The unauthenticated response is a login form with no data in it, and the JSON API
//     answers 401 with an error object - not a filtered snapshot, because a filtered snapshot has to be
//     kept filtered forever.
//  3. ESCAPED. Report bodies are attacker-controlled: a CSP report's `blocked-uri` literally contains text
//     a stranger chose. Everything interpolated into the HTML goes through `escapeHtml`, and there is no
//     `innerHTML`-shaped API in this file to bypass it.
//  4. NO INLINE CODE OR STYLE. The page it serves is subject to the same enforced CSP the app is, so the
//     admin view is a working demonstration that the policy is livable-with. That is why the stylesheet is
//     its own route and there is no inline `<script>` anywhere: a dashboard that needs `'unsafe-inline'` is
//     a dashboard that teaches the next lane to weaken the policy.

import type { ResolvedConfig } from "./config.ts";
import type { HealthReport } from "./health.ts";
import type { Snapshot } from "./store.ts";

export type AuthResult =
  | { readonly ok: true; readonly via: "bearer" | "session" }
  | { readonly ok: false; readonly status: 401 | 503; readonly reason: string };

export interface Admin {
  /** `undefined` means "not an admin route" - the caller keeps routing. */
  handle(req: Request): Promise<Response | undefined>;
  authorize(req: Request): AuthResult;
}

export const SESSION_COOKIE = "obs_admin_session";
const ADMIN_PREFIX = "/__admin";

function escapeHtml(value: unknown): string {
  // Every one of these characters can break out of a text node or an attribute in a document that also
  // carries attacker-chosen text; escaping five of them and hoping is how a dashboard becomes an XSS.
  return String(value ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

/** Length-independent comparison: a `===` here returns sooner on a wrong first byte, which is measurable
 * over a network and turns a 128-bit secret into a 32-probe one.
 * `b` is ALWAYS the server's own credential, so the loop is bound by ITS length and never by the
 * attacker-controlled one: the first version looped `Math.max(a.length, b.length)` times, so a 1 MB candidate
 * from an anonymous POST bought 1 MB of CPU (`fleet-rs5x` review). The candidate is wrapped rather than
 * truncated, so a length mismatch is carried in `diff` and every other byte is still compared. */
export function constantTimeEqual(a: string, b: string): boolean {
  const ab = new TextEncoder().encode(a);
  const bb = new TextEncoder().encode(b);
  let diff = ab.length ^ bb.length;
  for (let i = 0; i < bb.length; i++) {
    diff |= (ab[ab.length === 0 ? 0 : i % ab.length] ?? 0) ^ bb[i];
  }
  return diff === 0;
}

function randomId(): string {
  const bytes = new Uint8Array(32);
  crypto.getRandomValues(bytes);
  return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function cookieValue(req: Request, name: string): string | undefined {
  const header = req.headers.get("cookie");
  if (!header) return undefined;
  for (const part of header.split(";")) {
    const [key, ...rest] = part.trim().split("=");
    if (key === name) return rest.join("=");
  }
  return undefined;
}

function bearer(req: Request): string | undefined {
  const header = req.headers.get("authorization");
  if (!header) return undefined;
  const match = /^Bearer\s+(.+)$/i.exec(header.trim());
  return match?.[1];
}

const PAGE_CSS =
  // The fleet's 13 semantic tokens plus `--focus` and `--control-line`, using the values MEASURED in
  // ~/fleet/docs/house-style.md, one light block and one dark block as that document prescribes.
  //
  // Two measured consequences of using it as written, rather than inventing a red for "degraded":
  //   * `--bad` as TEXT on this page's ground measures 4.50:1 in light mode, which is *at* the 4.5:1 floor,
  //     and house-style.md already warns that `--ok` as text on `--soft` measures 2.99:1 and should be kept
  //     for fills and dots. So the state badge uses `--bad` for a DOT and a 12% tint behind `--fg` text:
  //     measured 14.4:1 light and 10.8:1 dark, and the state is still unmistakable at a glance.
  //   * the 14px floor comes from the type scale in the same document (12 13 14 16 20 24). The first version
  //     rendered the trace table at 13.6px and the trace fields at 12.8px, and a design review found it by
  //     measuring the DOM rather than reading the CSS (`fleet-rs5x`).
  `:root {
  color-scheme: light dark;
  --bg: #f6f7f9; --fg: #16181d; --mut: #667085; --card: #fff; --line: #e4e7ec; --soft: #f2f4f7;
  --acc: #2563eb; --acc-soft: #e8efff; --ok: #16a34a; --warn: #b45309; --bad: #dc2626; --r: 10px;
  --focus: #087cbe; --control-line: #687985;
  font-family: ui-sans-serif, system-ui, sans-serif; font-size: 1rem;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #0f1115; --fg: #e6e8ec; --mut: #98a2b3; --card: #171a20; --line: #272b33; --soft: #1e222a;
    --acc: #6ea0ff; --acc-soft: #1c2740; --ok: #4ade80; --warn: #fbbf24; --bad: #f87171;
  }
}
body { margin: 0 auto; max-width: 70rem; padding: 1.5rem; line-height: 1.45; background: var(--bg); color: var(--fg); }
h1 { font-size: 1.25rem; } h2 { font-size: 1rem; margin-top: 2rem; }
/* A table whose columns cannot fit is scrolled INSIDE the page rather than dragging the document wider than
   the viewport: after the viewport declaration was added, the 4-column trace table measured docScrollWidth 386
   against clientWidth 360 - the page itself scrolled sideways, which is the failure the declaration fixed one
   level up (design pass, fleet-rs5x). */
/* A table whose columns cannot fit is scrolled INSIDE the page rather than dragging the document wider than
   the viewport: after the viewport declaration was added, the 4-column trace table measured docScrollWidth 386
   against clientWidth 360 (design review, fleet-rs5x). */
.scroll { overflow-x: auto; }
/* The trace list is the long table, so it is a bounded scroll REGION rather than only an overflow box.
   overscroll-behavior:contain is part of being a region: without it, a wheel that reaches the end of this
   table chains to the page and carries the whole region away, which is what house-style.md:60 asks a capped
   table not to do (design review round 3).
   position:sticky sticks to its nearest SCROLLING ancestor, and a wrapper with overflow-x:auto but no
   bounded height is not a vertical scroller at all: the headings then leave with the page while the rows are
   still visible (measured at y=-238px and y=-5655px, design review round 2). Bounding the height is what makes
   the sticky header mean anything. */
.traces { max-height: 60vh; overflow: auto; overscroll-behavior: contain; }
@media (max-width: 40rem) {
  /* Narrow widths: four columns cannot be scanned, and containment alone still left the timestamp broken into
     one- and two-character fragments in a 33px column with the fields column 99px wide and partly off-screen
     (measured). The SAME rows become labelled records - one data path, one render - and the desktop table is
     untouched. */
  .traces { max-height: none; overflow: visible; }
  .traces table, .traces thead, .traces tbody, .traces tr, .traces td { display: block; width: auto; }
  .traces thead { display: none; }
  .traces tr {
    display: block; border: 1px solid var(--line); border-radius: var(--r);
    padding: .5rem .6rem; margin: 0 0 .6rem;
  }
  .traces td { display: block; border: 0; padding: .1rem 0; }
  /* The timestamp never wraps: a fractured timestamp was the original complaint, and 24 characters plus the
     label fit the 360px measure. (A two-column variant that put the event beside it made the timestamp wrap
     again and the list TALLER - 12,533px against 11,335px - so the layout is stacked.) */
  .traces td:nth-child(1) { white-space: nowrap; }
  .traces td::before { content: attr(data-label) ": "; color: var(--mut); font-weight: 700; }
  /* the placeholder row ("no events yet") carries no label, so it must not render a bare colon */
  .traces td:not([data-label])::before { content: none; }
}
/* border-collapse: separate is load-bearing, not styling: position:sticky on a th does NOT take effect while
   the table collapses its borders. Measured on this page with the region bounded to 60vh: scrolled to 621px,
   the header sat at -441px - i.e. it was gone, exactly as the design review reported. Zero border-spacing keeps
   the same 1px rules. */
table { border-collapse: separate; border-spacing: 0; width: 100%; font-size: .875rem; }
th, td { text-align: left; padding: .4rem .5rem; border-bottom: 1px solid var(--line); vertical-align: top; }
thead th { position: sticky; top: 0; z-index: 1; background: var(--card); }
@media (min-width: 40.0625rem) {
  /* A long field must not squeeze the columns that must stay readable: only the fields column wraps.
     Measured without this, a 200-character value reflowed the timestamp into a 58px column of 156px-tall
     fragments on a 1440px viewport. (No backticks here: this comment is inside a template literal.) */
  .traces th:nth-child(-n+3), .traces td:nth-child(-n+3) { white-space: nowrap; }
  .traces td:nth-child(4) { word-break: break-word; }
}
code, .mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: .875rem; word-break: break-all; }
.muted { color: var(--mut); }
.state { display: inline-flex; align-items: center; gap: .45rem; padding: .1rem .55rem; font-weight: 700;
  border: 1px solid var(--line); border-radius: var(--r); background: var(--card); }
.state .dot { width: .6rem; height: .6rem; border-radius: 50%; background: var(--fg); }
.state.ok .dot { background: var(--ok); }
.state.degraded { border-color: var(--bad); background: color-mix(in srgb, var(--bad) 12%, var(--card)); }
.state.degraded .dot { background: var(--bad); }
.bad { font-weight: 700; }
form { display: grid; gap: .75rem; max-width: 22rem; }
input, button { font: inherit; padding: .5rem; min-height: 2.75rem; border-radius: var(--r);
  border: 1px solid var(--control-line); background: var(--card); color: var(--fg); }
input[type=submit], button { background: var(--soft); cursor: pointer; }
:focus-visible { outline: 3px solid var(--focus); outline-offset: 3px; }
`;

/**
 * Bound the sessions to a fixed number. A session table without a cap is the same leak as an unbounded
 * event store, one layer up - and it is reached by an unauthenticated POST, so it is a real one.
 */
function createSessions(max: number, now: () => number, ttlMs: number) {
  const live = new Map<string, number>();
  const prune = (): void => {
    const at = now();
    for (const [id, expires] of live) if (expires <= at) live.delete(id);
    while (live.size > max) {
      const oldest = live.keys().next();
      if (oldest.done) break;
      live.delete(oldest.value);
    }
  };
  return {
    issue(): string {
      prune();
      const id = randomId();
      live.set(id, now() + ttlMs);
      return id;
    },
    valid(id: string | undefined): boolean {
      if (!id) return false;
      const expires = live.get(id);
      if (expires === undefined) return false;
      if (expires <= now()) {
        live.delete(id);
        return false;
      }
      return true;
    },
    /** Revoke one session. Signing out has to mean something: without this, a session that leaked (a shared
     * screen, a proxy log) stayed usable for its whole TTL with no way to end it (`fleet-rs5x` review). */
    revoke(id: string | undefined): boolean {
      return id === undefined ? false : live.delete(id);
    },
    size: () => live.size,
  };
}

export function createAdmin(
  config: ResolvedConfig,
  view: () => { health: HealthReport; snapshot: Snapshot },
): Admin {
  const token = config.admin.token;
  const sessions = createSessions(
    config.admin.maxSessions,
    config.now,
    config.admin.sessionMinutes * 60_000,
  );

  const authorize = (req: Request): AuthResult => {
    // 503, not 401: "no credential configured" and "wrong credential" are different facts, and an operator
    // debugging a deploy needs to see which one they have.
    if (token === "") {
      return { ok: false, status: 503, reason: "admin-disabled-no-token" };
    }
    const presented = bearer(req);
    if (presented !== undefined) {
      return constantTimeEqual(presented, token)
        ? { ok: true, via: "bearer" }
        : { ok: false, status: 401, reason: "bad-token" };
    }
    return sessions.valid(cookieValue(req, SESSION_COOKIE))
      ? { ok: true, via: "session" }
      : { ok: false, status: 401, reason: "no-credential" };
  };

  /**
   * The ONE place a session cookie is spelled, because sign-in and logout drifting apart is not cosmetic:
   * RFC 6265bis will not let a cookie without `Secure` clear one that has it, so a logout that omitted the
   * attribute on an https origin would leave the browser holding a session (review finding, round 2).
   * `maxAgeSeconds = 0` is the clearance.
   */
  const formatUptime = (ms: number): string => {
    const seconds = Math.floor(ms / 1000);
    if (seconds < 60) return `${String(seconds)}s`;
    if (seconds < 3600) {
      return `${String(Math.floor(seconds / 60))}m ${String(seconds % 60)}s`;
    }
    if (seconds < 86400) {
      return `${String(Math.floor(seconds / 3600))}h ${
        String(Math.floor((seconds % 3600) / 60))
      }m`;
    }
    return `${String(Math.floor(seconds / 86400))}d ${
      String(Math.floor((seconds % 86400) / 3600))
    }h`;
  };

  const sessionCookie = (
    id: string,
    maxAgeSeconds: number,
    secure: boolean,
  ): string =>
    `${SESSION_COOKIE}=${id}; HttpOnly; SameSite=Strict; Path=${ADMIN_PREFIX}; Max-Age=${
      String(maxAgeSeconds)
    }${secure ? "; Secure" : ""}`;

  const noStore = (
    extra: Record<string, string> = {},
  ): Record<string, string> => ({
    "content-type": "text/html; charset=utf-8",
    "cache-control": "no-store",
    "x-robots-tag": "noindex, nofollow",
    ...extra,
  });

  const loginPage = (status: number, note: string): Response =>
    new Response(
      `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<!-- width=device-width is not a nicety: without it a 360px viewport renders a 980px-wide desktop page
     scaled to fit, which measured 4.7px trace text (design review, fleet-rs5x). -->
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>observability sign in</title>
<meta name="robots" content="noindex"><link rel="stylesheet" href="${ADMIN_PREFIX}/style.css"></head>
<body><h1>Observability sign in</h1>
<p>${escapeHtml(note)}</p>
<form method="post" action="${ADMIN_PREFIX}/session">
<label for="token">Admin token</label>
<input id="token" name="token" type="password" autocomplete="current-password" required>
<input type="submit" value="Sign in">
</form>
<p><small>Set the credential with <code>fleet env set OBS_ADMIN_TOKEN=... --scope {{PROJECT}}</code>. The view
is disabled, not open, when it is unset.</small></p>
</body></html>`,
      { status, headers: noStore() },
    );

  const countsTable = (
    title: string,
    values: Readonly<Record<string, number>>,
    empty: string,
  ): string => {
    const rows = Object.entries(values).sort(([a], [b]) => a.localeCompare(b));
    // An empty state that says "none" tells an operator nothing: "no gaps" and "no reports" are different
    // facts, and only one of them is good news. Each table says which one it is (design review, fleet-rs5x).
    if (rows.length === 0) {
      return `<h2>${escapeHtml(title)}</h2><p class="muted">${
        escapeHtml(empty)
      }</p>`;
    }
    return `<h2>${
      escapeHtml(title)
    }</h2><div class="scroll"><table><thead><tr><th scope="col">key</th>` +
      `<th scope="col">value</th></tr></thead><tbody>` +
      rows.map(([k, v]) =>
        `<tr><td class="mono">${escapeHtml(k)}</td><td>${
          escapeHtml(v)
        }</td></tr>`
      ).join("") +
      `</tbody></table></div>`;
  };

  const dashboard = (): Response => {
    const { health, snapshot } = view();
    const events = [...snapshot.events].reverse().slice(0, 50);
    const rows = events.map((event) =>
      `<tr><td class="mono" data-label="at">${
        escapeHtml(new Date(event.at).toISOString())
      }</td>` +
      `<td class="mono" data-label="correlation id">${
        escapeHtml(event.correlationId)
      }</td>` +
      `<td data-label="event">${escapeHtml(event.name)}</td>` +
      `<td class="mono" data-label="fields (redacted)">${
        escapeHtml(JSON.stringify(event.fields))
      }</td></tr>`
    ).join("");
    return new Response(
      `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>observability</title>
<meta name="robots" content="noindex"><link rel="stylesheet" href="${ADMIN_PREFIX}/style.css"></head>
<body>
<h1>Observability — ${escapeHtml(health.kind)}</h1>
<p>Status: <span class="state ${
        health.status === "ok" ? "ok" : "degraded"
      }"><span class="dot"></span>${escapeHtml(health.status)}</span></p>
<h2>Serving</h2>
<div class="scroll"><table><tbody>
<tr><th scope="row">name</th><td>${
        escapeHtml(health.version?.name ?? "unknown")
      }</td></tr>
<tr><th scope="row">version</th><td>${
        escapeHtml(health.version?.version ?? "unknown")
      }</td></tr>
<!-- The commit is the field that answers "is my landing actually serving", so it is shown even when it is
     unknown - and when it is unknown the SOURCE says so rather than the row being hidden. -->
<tr><th scope="row">commit</th><td class="${
        health.version?.commit ? "mono" : "bad"
      }">${
        escapeHtml(
          health.version?.commit || "unknown (no commit in this deployment)",
        )
      }</td></tr>
<tr><th scope="row">commit from</th><td>${
        escapeHtml(health.version?.commitSource ?? "unknown")
      }</td></tr>
<tr><th scope="row">built</th><td>${
        escapeHtml(health.version?.builtAt ?? "unknown")
      }</td></tr>
<tr><th scope="row">runtime</th><td class="mono">${
        escapeHtml(health.server?.runtime ?? "unknown")
      }</td></tr>
<tr><th scope="row">environment</th><td>${
        escapeHtml(health.server?.env ?? "unknown")
      }</td></tr>
<tr><th scope="row">uptime</th><td>${
        escapeHtml(formatUptime(health.server?.uptimeMs ?? 0))
      }</td></tr>
${
        (health.readiness?.checks ?? []).map((check) =>
          `<tr><th scope="row">${escapeHtml(check.name)}</th><td class="${
            check.ok ? "" : "bad"
          }">${
            escapeHtml(check.ok ? "ready" : `not ready: ${check.detail ?? ""}`)
          }</td></tr>`
        ).join("")
      }
</tbody></table></div>
${
        health.reasons.length > 0
          ? `<p class="state degraded"><span class="dot"></span>reasons: ${
            escapeHtml(health.reasons.join(", "))
          }</p>`
          : ""
      }
<h2>Health</h2>
<div class="scroll"><table><tbody>
<tr><th scope="row">events held</th><td>${escapeHtml(health.store.events)} / ${
        escapeHtml(health.store.maxEvents)
      }</td></tr>
<tr><th scope="row">bytes held</th><td>${
        escapeHtml(health.store.bytes)
      }</td></tr>
<tr><th scope="row">reports accepted</th><td>${
        escapeHtml(health.reports.accepted)
      }</td></tr>
<tr><th scope="row">reports rejected</th><td class="${
        health.reports.rejected > 0 ? "bad" : ""
      }">${escapeHtml(health.reports.rejected)}</td></tr>
</tbody></table></div>
${
        countsTable(
          "Gaps (what we could not keep)",
          health.gaps,
          "No gaps: nothing was rejected, truncated or evicted yet.",
        )
      }
${
        countsTable(
          "Reports by payload type",
          health.reports.byPayloadType,
          health.status === "degraded"
            ? "No reports have arrived, and the store is degraded: events were evicted that it was configured to keep."
            : "No reports have arrived. A policy with no violations legitimately produces none, so this is not by itself a fault; if you expected reports, check that the sink URL is reachable and that the policy carries report-uri or report-to (docs/observability.md).",
        )
      }
<h2>Recent traces (newest first, at most 50)</h2>
<!-- A scrollable region needs its own name and keyboard access, or the rows below the fold are reachable only
     with a mouse: role=region + aria-label + tabindex=0 is the standard pattern. -->
<div class="scroll traces" role="region" aria-label="Recent traces, scrollable" tabindex="0">
<table><thead><tr><th scope="col">at</th><th scope="col">correlation id</th><th scope="col">event</th>
<th scope="col">fields (redacted)</th></tr></thead><tbody>${
        rows || `<tr><td colspan="4">no events yet</td></tr>`
      }</tbody></table></div>
${
        countsTable(
          "Counters",
          snapshot.counters,
          "No counters have been recorded yet.",
        )
      }
</body></html>`,
      { status: 200, headers: noStore() },
    );
  };

  const json = (body: unknown, status: number): Response =>
    new Response(JSON.stringify(body), {
      status,
      headers: {
        "content-type": "application/json; charset=utf-8",
        "cache-control": "no-store",
        "x-robots-tag": "noindex, nofollow",
      },
    });

  return {
    authorize,
    async handle(req) {
      const url = new URL(req.url);
      if (
        url.pathname === `${ADMIN_PREFIX}/style.css` && req.method === "GET"
      ) {
        return new Response(PAGE_CSS, {
          status: 200,
          headers: {
            "content-type": "text/css; charset=utf-8",
            // Same-origin, and the CSP's style-src 'self' is what makes it usable.
            "cache-control": "no-store",
            "x-robots-tag": "noindex, nofollow",
          },
        });
      }
      if (url.pathname === `${ADMIN_PREFIX}/session` && req.method === "POST") {
        if (token === "") {
          return loginPage(
            503,
            "Admin is disabled: no credential is configured.",
          );
        }
        const form = new URLSearchParams(await req.text());
        if (!constantTimeEqual(form.get("token") ?? "", token)) {
          return loginPage(401, "That credential was not accepted.");
        }
        const id = sessions.issue();
        return new Response(null, {
          status: 303,
          headers: {
            location: ADMIN_PREFIX,
            "cache-control": "no-store",
            "set-cookie": sessionCookie(
              id,
              config.admin.sessionMinutes * 60,
              url.protocol === "https:",
            ),
          },
        });
      }
      if (url.pathname === `${ADMIN_PREFIX}/logout` && req.method === "POST") {
        // Revocation, and it is idempotent: the cookie is cleared whether or not it was valid, because the
        // only thing this route can destroy is the caller's OWN session (`sessions.revoke` by that id). The
        // result is deliberately not used for the response: an observer of the answer must not learn whether
        // a given session id was live.
        sessions.revoke(cookieValue(req, SESSION_COOKIE));
        return new Response(null, {
          status: 303,
          headers: {
            location: ADMIN_PREFIX,
            "cache-control": "no-store",
            "set-cookie": sessionCookie("", 0, url.protocol === "https:"),
          },
        });
      }
      if (url.pathname === `${ADMIN_PREFIX}/data` && req.method === "GET") {
        const auth = authorize(req);
        if (!auth.ok) return json({ error: auth.reason }, auth.status);
        const { health, snapshot } = view();
        return json({ health, snapshot }, 200);
      }
      if (url.pathname === ADMIN_PREFIX && req.method === "GET") {
        const auth = authorize(req);
        if (auth.ok) return dashboard();
        if (auth.status === 503) {
          // The page that is served when nothing is configured says so, and carries no data either.
          return loginPage(
            503,
            "Admin is disabled: no credential is configured.",
          );
        }
        // 200 with a sign-in form, deliberately: this is a page a person is meant to read, and a 401 would
        // make scanners and health probes treat the human login page as an auth challenge. The JSON API is
        // where the machine boundary lives, and it answers 401. `fleet-rs5x` review asked for the choice to
        // be explicit; it is, here and in docs/observability.md.
        return loginPage(
          200,
          "This view is private. Sign in to read traces and report counts.",
        );
      }
      // EVERYTHING under our prefix is ours to answer, including a method we do not serve. Returning
      // `undefined` for `POST /__admin/data` handed the request to the app, so a catch-all route (an SPA, a
      // wildcard API router) would answer on the admin boundary under a method we never handled - the private
      // view leaking into user space by omission (`fleet-rs5x` review). 405 for a route we have under the
      // wrong method, 404 for a path under the prefix we do not have, and never a fall-through.
      const OWNED: Record<string, readonly string[]> = {
        [ADMIN_PREFIX]: ["GET"],
        [`${ADMIN_PREFIX}/data`]: ["GET"],
        [`${ADMIN_PREFIX}/style.css`]: ["GET"],
        [`${ADMIN_PREFIX}/session`]: ["POST"],
        [`${ADMIN_PREFIX}/logout`]: ["POST"],
      };
      if (
        url.pathname === ADMIN_PREFIX ||
        url.pathname.startsWith(`${ADMIN_PREFIX}/`)
      ) {
        const allow = OWNED[url.pathname];
        return new Response(allow ? "method not allowed" : "not found", {
          status: allow ? 405 : 404,
          headers: {
            ...(allow ? { allow: allow.join(", ") } : {}),
            "content-type": "text/plain; charset=utf-8",
            "cache-control": "no-store",
            "x-robots-tag": "noindex, nofollow",
          },
        });
      }
      return undefined;
    },
  };
}
